// src/macOS/CalculatorWindowView.swift
import SwiftUI
import AppKit
import StoreKit
import EnterCalcCore

// Scales a baseline point size by the user's Dynamic Type preference for the
// given text style, never shrinking below the baseline (returns >= 1.0).
private func macPreferredTextScale(for style: NSFont.TextStyle, baseline: CGFloat) -> CGFloat {
    let preferredSize = NSFont.preferredFont(forTextStyle: style).pointSize
    guard preferredSize.isFinite, baseline > 0 else { return 1.0 }
    return max(1.0, preferredSize / baseline)
}

// The Text Size setting's scale when the user has chosen one (#148), otherwise
// the system's preferred size for the style, as above.
private func macTextScale(_ storedTextSize: String, for style: NSFont.TextStyle, baseline: CGFloat) -> CGFloat {
    TextSizePreference(storedValue: storedTextSize).relativeScale
        ?? macPreferredTextScale(for: style, baseline: baseline)
}

// Plays the button click sound, but only for genuine mouse clicks. Keyboard and
// programmatic activations are filtered out so typing stays silent.
@MainActor
private enum MacButtonSoundFeedback {
    static func playIfNeeded(disabled: Bool, isEnterKey: Bool = false) {
        guard !disabled else { return }
        guard let eventType = NSApp.currentEvent?.type, eventType.isButtonSoundMouseInteraction else {
            return
        }

        if isEnterKey {
            CalculatorButtonSound.playEnterClick()
        } else {
            CalculatorButtonSound.playClick()
        }
    }
}

private extension NSEvent.EventType {
    var isButtonSoundMouseInteraction: Bool {
        switch self {
        case .leftMouseDown, .leftMouseUp,
             .rightMouseDown, .rightMouseUp,
             .otherMouseDown, .otherMouseUp:
            return true
        default:
            return false
        }
    }
}

// Main macOS calculator window. Hosts the display, keypad, and the history /
// rounding / settings overlays, and owns per-window settings and sizing. Each
// window gets its own view model, so windows are independent.
struct CalculatorWindowView: View {
    // Only one overlay pane is visible at a time; nil means none.
    private enum OverlayPane {
        case history
        case rounding
        case settings
        case vat
        case tip
        /// Measure mode's result unit and precision (#139).
        case unit
    }

    @ObservedObject var viewModel: CalculatorViewModel
    @ObservedObject private var systemAppearance = SystemAppearanceMonitor.shared
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotionEnabled
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.requestReview) private var requestReview
    @ScaledMetric(relativeTo: .largeTitle) private var displayDynamicTypeScale: CGFloat = 1.0
    @AppStorage(TextSizePreference.storageKey) private var storedTextSize = TextSizePreference.system.rawValue
    @State private var showHistory: Bool = false
    @State private var userToggledHistory: Bool = false
    @State private var flashCopy: Bool = false
    @State private var currentWidth: CGFloat = 0
    @State private var appliedStoredSize: Bool = false
    @State private var menuHover: Bool = false
    @State private var newWindowHover: Bool = false
    @State private var historyHover: Bool = false
    @State private var activeOverlay: OverlayPane? = nil
    @State private var historyTrashHover: Bool = false
    @State private var historyCloseHover: Bool = false
    @State private var historyResizeHover: Bool = false
    @State private var didClearHistoryOverlay: Bool = false
    @State private var displayHover: Bool = false
    @State private var windowReference: NSWindow? = nil
    /// This window's page, for counting its calculations towards the review gate.
    @State private var reviewPageID = UUID()
    /// When an action key last announced the display, so the display's own
    /// change announcement does not talk over it.
    @State private var actionAnnouncedAt: Date?
    @State private var showCopyToast: Bool = false
    @State private var copyToastDismissWorkItem: DispatchWorkItem?
    @State private var operatorRevealProgress: Double = 0.0
    @State private var operatorAnimFadeOpacity: Double = 1.0
    @State private var historyOverlayHeight: CGFloat? = nil
    @State private var historyOverlayResizeStartHeight: CGFloat = 0
    @State private var isResizingHistoryOverlay: Bool = false
    @State private var keypadResizeHover: Bool = false
    @State private var isResizingKeypadHeight: Bool = false
    @State private var keypadResizeGestureStartMultiplier: Double = 1.0
    @State private var liveKeypadHeightMultiplier: Double? = nil
    @State private var operationTextMeasuredHeight: CGFloat = 0
    @State private var lastDefaultKeypadHeight: CGFloat = 0

    private let minimumWindowWidthPoints: CGFloat = 280
    private let minimumWindowHeightPoints: CGFloat = 452
    private let fallbackBackingScaleFactor: CGFloat = 2
    private let outerHorizontalPadding: CGFloat = 8 * 2
    private let historyPanelWidth: CGFloat = 240
    private let historySpacing: CGFloat = 6
    private let calculatorContentCoordinateSpace = "calculatorContent"
    @State private var windowSettings: CalculatorScreenSettings
    /// This window's number among the open calculator windows, for VoiceOver
    /// (#145): "Window 2".
    @State private var windowOrdinal: Int?
    /// Tab has moved keyboard focus onto a control, until typing or closing a
    /// pane hands it back to the calculator (#164).
    @State private var isTabNavigating = false
    @State private var windowAnnouncedAt: Date?
    /// Live hold-and-drag reassignment of a configurable key, if one is running.
    @State private var functionChooser: FunctionKeyChooserSession? = nil
    // Currency-mode tool settings (#92, #124).
    // Rates and edited presets are kept across launches and shared with iOS's
    // keys (#124). The VAT rate starts on the region's standard rate.
    @AppStorage(RateToolPreferences.vatRateKey) private var storedVATRate = ""
    @AppStorage(RateToolPreferences.vatPresetOverridesKey) private var storedVATPresetOverrides = ""
    @AppStorage(RateToolPreferences.tipRateKey) private var storedTipRate = ""
    @AppStorage(RateToolPreferences.tipPresetOverridesKey) private var storedTipPresetOverrides = ""
    @StateObject private var rateEditor = RateEditor()
    @State private var sessionVATRate: Decimal?
    @State private var sessionTipRate: Decimal?
    @State private var vatRemovesTax: Bool = false
    @AppStorage("window.width") private var storedWindowWidth: Double = 0
    @AppStorage("window.height") private var storedWindowHeight: Double = 0
    @AppStorage("window.historyOpen") private var storedHistoryOpen: Bool = false
    @AppStorage("window.historyOverlayHeight") private var storedHistoryOverlayHeight: Double = 0

    init(viewModel: CalculatorViewModel) {
        _viewModel = ObservedObject(wrappedValue: viewModel)
        _windowSettings = State(initialValue: Self.loadStoredSettings())
    }

    private func verticalLockedTranslation(_ value: DragGesture.Value) -> CGFloat {
        value.location.y - value.startLocation.y
    }

    private var palette: Palette { currentTheme.palette(using: colorScheme, increasedContrast: colorSchemeContrast == .increased) }

    // Color scheme this window is actually drawing in. Resolved from the theme
    // itself rather than the ambient environment so that selecting `system`
    // repaints the SwiftUI content in step with the native window chrome instead
    // of waiting for the next event that happens to re-resolve the environment.
    private var colorScheme: ColorScheme {
        currentTheme.preferredColorScheme ?? systemAppearance.colorScheme
    }

    private var currentTheme: AppTheme {
        AppTheme(rawValue: windowSettings.themeRawValue) ?? .system
    }

    // "Enter" is an English word; every other language uses the symbol.
    private var equalsButtonTitle: String {
        let usesEnterWord = EqualsKeyLabel.usesEnterWord(
            resolvedLocalizationCode: resolvedLocalizationCode(for: windowSettings.languageCode)
        )
        return usesEnterWord
            ? macLocalized("key.enter", bundle: currentLocalizationBundle)
            : EqualsKeyLabel.symbol
    }

    private var currentNumberFormatStyle: NumberFormatStyle {
        NumberFormatStyle(rawValue: windowSettings.numberFormatStyleRawValue) ?? NumberFormatStyle.detected()
    }

    private var effectiveHistoryTextScale: CGFloat {
        macTextScale(storedTextSize, for: .body, baseline: 13)
    }

    private var currentLocalizationBundle: Bundle? {
        isDefaultLocalizationSelection(windowSettings.languageCode)
            ? nil
            : localizationBundle(for: windowSettings.languageCode)
    }

    private func logUI(_ message: String) {
        DebugLog.emit("UI", message)
    }

    private func debugKeyCharacters(_ text: String?) -> String {
        guard let text else { return "nil" }
        if text.isEmpty { return "\"\"[]" }
        let scalarList = text.unicodeScalars
            .map { "U+\(String($0.value, radix: 16, uppercase: true))" }
            .joined(separator: ",")
        return "\"\(text)\"[\(scalarList)]"
    }

    // Bridges this window's calculator actions to the menu bar (Copy, Paste,
    // Undo, etc.) via FocusedValues so the active window drives the menus.
    private var actionContext: CalculatorActionContext {
        CalculatorActionContext(
            copy: { copyCurrentResultToPasteboard() },
            copyOperation: { copyCurrentOperationToPasteboard() },
            canCopyOperation: viewModel.hasOperationToCopy,
            // Menu commands that change the display close an open VAT/Tip pane
            // first, the same as typing does, so the pane can't drift from it.
            paste: { closeToolPane(); viewModel.pasteFromPasteboard() },
            undo: { closeToolPane(); viewModel.undo() },
            redo: { closeToolPane(); viewModel.redo() },
            canUndo: viewModel.canUndo,
            canRedo: viewModel.canRedo,
            clear: { closeToolPane(); viewModel.clearEntry() },
            clearAll: { closeToolPane(); viewModel.clearAll() },
            currentMode: CalculatorMode.current(for: viewModel),
            selectMode: { selectMode($0) }
        )
    }

    private var keypadColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 4), count: 4)
    }

    private var compactHistoryWidthThreshold: CGFloat {
        minimumCalculatorPaneWidth + historyPanelWidth + historySpacing + outerHorizontalPadding
    }

    private var minimumCalculatorPaneWidth: CGFloat {
        let minimumContentWidth = minimumContentSize(window: currentWindow()).width
        return max(280, minimumContentWidth - outerHorizontalPadding)
    }

    private func headerHoverBackground(_ hovering: Bool) -> Color {
        guard hovering else { return .clear }
        return palette.headerHover
    }

    private var usesCompactHistoryOverlay: Bool {
        currentWidth <= compactHistoryWidthThreshold
    }

    private var showHistoryOverlay: Bool {
        activeOverlay == .history
    }

    private var showVATOverlay: Bool {
        activeOverlay == .vat
    }

    private var showTipOverlay: Bool {
        activeOverlay == .tip
    }

    private var showUnitOverlay: Bool {
        activeOverlay == .unit
    }

    private var showRoundingOverlay: Bool {
        activeOverlay == .rounding
    }

    private var showSettingsOverlay: Bool {
        activeOverlay == .settings
    }

    var body: some View {
        // Kept outside the window's long modifier chain, which is already at
        // the edge of what the compiler can type-check in time.
        windowContent
            .onChange(of: viewModel.completedCalculationCount) { _, count in
                requestReviewIfEarned(completedCount: count)
            }
    }

    private var windowContent: some View {
        GeometryReader { geo in
            HStack(spacing: 6) {
                calculatorPane

                if showHistory && !usesCompactHistoryOverlay {
                    HistoryPanel(
                        entries: viewModel.history,
                        onSelect: { entry in viewModel.reuse(entry) },
                        onClear: { viewModel.clearHistory() },
                        onCopyOperation: { entry in copyHistoryEntryOperationToPasteboard(entry) },
                        palette: palette,
                        textScale: effectiveHistoryTextScale,
                        presentLine: { [viewModel] in viewModel.presentedHistoryLine($1, for: $0) }
                    )
                    .frame(width: historyPanelWidth)
                    // Behind the Edit Action chooser, out of reach like the
                    // rest of the window (#145).
                    .disabled(functionChooser != nil)
                    .accessibilityHidden(functionChooser != nil)
                    // Clickable beside an open pane, but out of the Tab order
                    // so the keyboard stays in the pane (#164).
                    .keyboardNavigable(!isKeypadCovered)
                }
            }
            .padding(8)
            .background(surfaceColor)
            .overlay { functionChooserOverlay }
            .environment(\.macLocalizationBundle, currentLocalizationBundle)
            // Always an explicit scheme (never nil) so nested views that read
            // `@Environment(\.colorScheme)` — the settings sheet and overlays —
            // resolve to the same appearance this window computed.
            .preferredColorScheme(colorScheme)
            .background(CalculatorWindowResolver { window in
                guard windowReference !== window else {
                    return
                }

                windowReference = window
            })
            .focusedSceneValue(\.calculatorActions, actionContext)
            .onDisappear {
                MacWindowNumbers.release(windowOrdinal)
                windowOrdinal = nil
            }
            .onAppear {
                if windowOrdinal == nil { windowOrdinal = MacWindowNumbers.claim() }
                NSApp.activate(ignoringOtherApps: true)
                normalizeWindowLanguageIfNeeded()
                applyCurrentWindowSettings()
                currentWidth = geo.size.width
                historyOverlayHeight = loadStoredHistoryOverlayHeight()
                DispatchQueue.main.async {
                    updateWindowMinSize()
                    applyStoredWindowSizeIfNeeded()
                    updateHistoryVisibility(for: currentWidth)
                }
                startOperatorIntroAnimation()
            }
            .onChange(of: windowReference?.windowNumber) {
                guard let window = windowReference else {
                    return
                }

                applyCurrentWindowSettings()
                if window.isKeyWindow { announceWindow() }
            }
            // Leaving Currency or Measure mode takes its panes with it.
            .onChange(of: CalculatorMode.current(for: viewModel)) { _, _ in
                dismissCurrencyToolsIfNeeded()
            }
            .onChange(of: scenePhase) { _, newPhase in
                guard newPhase == .active, isDefaultLocalizationSelection(windowSettings.languageCode) else {
                    return
                }

                applyCurrentWindowSettings()
                startOperatorIntroAnimation()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
                guard let window = notification.object as? NSWindow,
                      window === windowReference else {
                    return
                }

                applyCurrentWindowSettings()
                announceWindow()
            }
            .onReceive(NotificationCenter.default.publisher(for: .enterCalcToggleHistoryPanel)) { _ in
                let isFocusedWindow = windowReference?.isKeyWindow == true || windowReference?.isMainWindow == true
                guard isFocusedWindow else { return }
                toggleHistoryVisibility()
            }
            .onReceive(NotificationCenter.default.publisher(for: .enterCalcToggleRoundingPanel)) { _ in
                let isFocusedWindow = windowReference?.isKeyWindow == true || windowReference?.isMainWindow == true
                guard isFocusedWindow else { return }
                toggleRoundingOverlay()
            }
            .onReceive(NotificationCenter.default.publisher(for: .enterCalcGrowDisplayArea)) { _ in
                let isFocusedWindow = windowReference?.isKeyWindow == true || windowReference?.isMainWindow == true
                guard isFocusedWindow else { return }
                _ = adjustDisplayHeightFromKeyboard(byPoints: Self.keyboardDisplayResizeStep)
            }
            .onReceive(NotificationCenter.default.publisher(for: .enterCalcShrinkDisplayArea)) { _ in
                let isFocusedWindow = windowReference?.isKeyWindow == true || windowReference?.isMainWindow == true
                guard isFocusedWindow else { return }
                _ = adjustDisplayHeightFromKeyboard(byPoints: -Self.keyboardDisplayResizeStep)
            }
            .onChange(of: geo.size.width) { _, width in
                currentWidth = width
                updateHistoryVisibility(for: width)
            }
            .background(
                KeyCaptureView { event in
                    handleKeyAndSpeak(event)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
            )
            .overlay(alignment: .top) {
                if showCopyToast {
                    copiedToast
                        .padding(.top, 12)
                        .transition(.opacity)
                }
            }
            .keyEventMonitor { event in
                handleKeyAndSpeak(event)
            }
            .onChange(of: showHistory) {
                updateWindowMinSize()
                logUI("showHistory changed -> \(showHistory) keyWindow#\(NSApp.keyWindow?.windowNumber ?? -1)")
            }
        }
    }

    private var calculatorPane: some View {
        let headerToDisplaySpacing: CGFloat = 8
        let separatorHeight: CGFloat = 32
        let minimumDisplayHeight: CGFloat = 108
        let minimumKeypadHeight: CGFloat = 140
        let multiplier = activeKeypadHeightMultiplier()
        // multiplier 1.0 = display shortest, 0.5 = display tallest
        let displayProgress = CGFloat((1.0 - multiplier) / 0.5)
        let keypadBottomPadding: CGFloat = outerHorizontalPadding / 2 - 1 + 3 * displayProgress

        return VStack(alignment: .trailing, spacing: 0) {
            HStack(spacing: 6) {
                header
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, headerToDisplaySpacing)
            .disabled(isWholeCalculatorCovered)

            GeometryReader { geo in
                let availableHeight = max(geo.size.height - keypadBottomPadding, 1)
                let maximumKeypadHeight = max(minimumKeypadHeight, availableHeight - minimumDisplayHeight - separatorHeight)
                let defaultKeypadHeight = maximumKeypadHeight
                let proposedKeypadHeight = defaultKeypadHeight * CGFloat(multiplier)
                let keypadHeight = min(max(proposedKeypadHeight, minimumKeypadHeight), maximumKeypadHeight)
                let displayHeight = max(minimumDisplayHeight, availableHeight - separatorHeight - keypadHeight)

                VStack(spacing: 0) {
                    display
                        .frame(maxWidth: .infinity, minHeight: displayHeight, maxHeight: displayHeight, alignment: .top)
                        .disabled(isWholeCalculatorCovered)

                    // Under a pane nothing can be pressed, so it leaves the
                    // keyboard's Tab order and VoiceOver (#145). The header,
                    // display, mode picker and VAT and TIP stay usable above
                    // the panes that leave them uncovered.
                    Group {
                        keypadResizeHandle(defaultKeypadHeight: defaultKeypadHeight, height: separatorHeight)

                        keypadArea
                            .frame(maxWidth: .infinity, minHeight: keypadHeight, maxHeight: keypadHeight, alignment: .top)
                    }
                    .disabled(isKeypadCovered)
                    .accessibilityHidden(isKeypadCovered)
                }
                .onChange(of: defaultKeypadHeight, initial: true) { _, newValue in
                    lastDefaultKeypadHeight = newValue
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: .top
        )
        .padding(.bottom, keypadBottomPadding)
        .coordinateSpace(name: calculatorContentCoordinateSpace)
        .overlayPreferenceValue(MemoryControlsBoundsKey.self) { anchor in
            GeometryReader { geo in
                if let anchor {
                    let controlsRect = geo[anchor]
                    let overlayTop = showSettingsOverlay
                        ? CGFloat.zero
                        : max(0, min(controlsRect.maxY, geo.size.height))
                    let defaultHistoryHeight = max(0, geo.size.height - overlayTop)
                    let overlayHeight = showSettingsOverlay
                        ? geo.size.height
                        : max(0, geo.size.height - overlayTop)
                    let historyHeight = resolvedHistoryOverlayHeight(
                        defaultHeight: defaultHistoryHeight,
                        windowHeight: geo.size.height
                    )

                    ZStack(alignment: .top) {
                        Color.black.opacity(activeOverlay == nil ? 0 : overlayScrimOpacity)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if activeOverlay != nil {
                                    closeActiveOverlay()
                                }
                            }
                            .allowsHitTesting(activeOverlay != nil)
                            .accessibilityHidden(true)
                            .animation(reduceMotionEnabled ? nil : .easeInOut, value: activeOverlay)
                            .padding(.horizontal, -8)
                            .padding(.top, -8)
                            .padding(.bottom, -8)

                        if showHistoryOverlay {
                            historyOverlay(defaultHeight: defaultHistoryHeight, windowHeight: geo.size.height, panelHeight: historyHeight)
                                .accessibilityPane(
                                    title: paneTitle("a11y.pane.history"),
                                    closedAnnouncement: paneClosed("a11y.pane.history"),
                                    onClose: { closeHistoryOverlay() }
                                )
                                .frame(width: geo.size.width, alignment: .top)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                                .allowsHitTesting(activeOverlay == .history)
                                .transition(.opacity)
                        } else if showVATOverlay {
                            vatOverlay()
                                .accessibilityPane(
                                    title: paneTitle("currency.vat.title"),
                                    closedAnnouncement: paneClosed("currency.vat.title"),
                                    onClose: { setActiveOverlay(nil) }
                                )
                                .paneTextScale(paneTextScale)
                                .paneHeightLimit(geo.size.height * 0.8)
                                .modifier(MacBottomPaneChrome(color: memoryOverlayBackgroundColor))
                                .frame(width: geo.size.width, alignment: .top)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                                .allowsHitTesting(activeOverlay == .vat)
                                .transition(.opacity)
                        } else if showTipOverlay {
                            tipOverlay()
                                .accessibilityPane(
                                    title: paneTitle("currency.tip.title"),
                                    closedAnnouncement: paneClosed("currency.tip.title"),
                                    onClose: { setActiveOverlay(nil) }
                                )
                                .paneTextScale(paneTextScale)
                                .paneHeightLimit(geo.size.height * 0.8)
                                .modifier(MacBottomPaneChrome(color: memoryOverlayBackgroundColor))
                                .frame(width: geo.size.width, alignment: .top)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                                .allowsHitTesting(activeOverlay == .tip)
                                .transition(.opacity)
                        } else if showUnitOverlay {
                            unitOverlay()
                                .accessibilityPane(
                                    title: paneTitle("measure.pane.title"),
                                    closedAnnouncement: paneClosed("measure.pane.title"),
                                    onClose: { setActiveOverlay(nil) }
                                )
                                .paneTextScale(paneTextScale)
                                .paneHeightLimit(geo.size.height * 0.8)
                                .modifier(MacBottomPaneChrome(color: memoryOverlayBackgroundColor))
                                .frame(width: geo.size.width, alignment: .top)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                                .allowsHitTesting(activeOverlay == .unit)
                                .transition(.opacity)
                        } else if showRoundingOverlay {
                            roundingOverlay()
                                .accessibilityPane(
                                    title: paneTitle("rounding.title"),
                                    closedAnnouncement: paneClosed("rounding.title"),
                                    onClose: { closeRoundingOverlay() }
                                )
                                .paneTextScale(paneTextScale)
                                .paneHeightLimit(geo.size.height * 0.8)
                                .modifier(MacBottomPaneChrome(color: memoryOverlayBackgroundColor))
                                .frame(width: geo.size.width, alignment: .top)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                                .allowsHitTesting(activeOverlay == .rounding)
                                .transition(.opacity)
                        } else if showSettingsOverlay {
                            settingsOverlay
                                .accessibilityPane(
                                    title: paneTitle("settings.title"),
                                    closedAnnouncement: paneClosed("settings.title"),
                                    onClose: { closeSettingsOverlay() }
                                )
                                .frame(width: geo.size.width, height: overlayHeight, alignment: .top)
                                .offset(y: overlayTop)
                                .transition(.opacity)
                        }
                    }
                    .allowsHitTesting(activeOverlay != nil)
                }
            }
        }
    }

    // MARK: - Sections

    private var header: some View {
        HStack(spacing: 6) {
            Menu {
                Button {
                    copyCurrentResultToPasteboard()
                } label: {
                    Label(macLocalized("copy", bundle: currentLocalizationBundle), systemImage: "doc.on.doc")
                }
                Button {
                    copyCurrentOperationToPasteboard()
                } label: {
                    Label(macLocalized("history.copyOperation", bundle: currentLocalizationBundle), systemImage: "doc.on.doc")
                }
                .disabled(!viewModel.hasOperationToCopy)
                Button {
                    viewModel.pasteFromPasteboard()
                } label: {
                    Label(macLocalized("paste", bundle: currentLocalizationBundle), systemImage: "doc.on.clipboard")
                }
                Divider()
                Button {
                    toggleSettingsOverlay()
                } label: {
                    Label(macLocalized("settings.title", bundle: currentLocalizationBundle), systemImage: "gearshape")
                }
            } label: {
                Image(systemName: "gearshape")
                    .font(EnterCalcFont.appFont(size: 16))
                    .foregroundStyle(primaryForeground)
                    .frame(width: 18, height: 18, alignment: .center)
                    .padding(6)
                    .background(headerHoverBackground(menuHover))
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .accessibilityLabel(Text(macLocalized("settings.title", bundle: currentLocalizationBundle)))
            .fixedSize()
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .onHover { hovering in
                menuHover = hovering
                hovering ? NSCursor.pointingHand.set() : NSCursor.arrow.set()
            }
            .onTapGesture { toggleSettingsOverlay() }
            // Tab reaches the gear and Space opens Settings (#164); its menu
            // stays on the right-click. Out of the Tab order while a pane is
            // open (#145).
            .keyboardPressable(cornerRadius: 4) { toggleSettingsOverlay() }
            .keyboardNavigable(!isKeypadCovered)

            Spacer()

            Button {
                toggleHistoryVisibility()
            } label: {
                Image(systemName: "clock.arrow.circlepath")
                    .frame(width: 18, height: 18, alignment: .center)
                    .padding(6)
                    .background(headerHoverBackground(historyHover))
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .buttonStyle(KeyboardPlainButtonStyle(cornerRadius: 4))
            .foregroundStyle(primaryForeground)
            .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .onHover { hovering in
                historyHover = hovering
                hovering ? NSCursor.pointingHand.set() : NSCursor.arrow.set()
            }
            .help(macLocalized("history.toggle", bundle: currentLocalizationBundle))
            // Tab stays in the open pane (#145): controls outside it stay
            // clickable but leave the keyboard's focus order.
            .keyboardNavigable(!isKeypadCovered)
            .accessibilityLabel(Text(macLocalized("history.toggle", bundle: currentLocalizationBundle)))

            Button {
                storeWindowSize()
                logUI("New window button tapped; keyWindow#\(NSApp.keyWindow?.windowNumber ?? -1)")
                openWindow(id: "main")
                focusNewestWindowSoon()
            } label: {
                Image(systemName: "plus.square.on.square")
                    .frame(width: 18, height: 18, alignment: .center)
                    .padding(6)
                    .background(headerHoverBackground(newWindowHover))
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .buttonStyle(KeyboardPlainButtonStyle(cornerRadius: 4))
            .foregroundStyle(primaryForeground)
            .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .onHover { hovering in
                newWindowHover = hovering
                hovering ? NSCursor.pointingHand.set() : NSCursor.arrow.set()
            }
            .help(macLocalized("window.new", bundle: currentLocalizationBundle))
            // Tab stays in the open pane (#145): controls outside it stay
            // clickable but leave the keyboard's focus order.
            .keyboardNavigable(!isKeypadCovered)
            .accessibilityLabel(Text(macLocalized("window.new", bundle: currentLocalizationBundle)))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var display: some View {
        let baseBasicFontSize: CGFloat = 12
        let baseResultFontSize: CGFloat = 48
        let displaySpacing: CGFloat = 4
        let baseBasicRowHeight: CGFloat = 16
        // The row under the display (mode, VAT, TIP) at half strength, as on
        // iPhone and iPad (#183).
        let basicBaseOpacity: Double = 0.5

        return GeometryReader { displayGeometry in
            let contentHeight = max(1, displayGeometry.size.height - 8 - 3)
            let textScale = TextSizePreference(storedValue: storedTextSize).relativeScale
                ?? max(displayDynamicTypeScale, macPreferredTextScale(for: .largeTitle, baseline: 26))
            // A bigger display gets larger text (#136, #148). The display's size comes
            // from the window and keypad, not the text, so this holds still while typing.
            let fontSizes = DisplayTextSizing.fontSizes(
                contentHeight: contentHeight - baseBasicRowHeight,
                contentWidth: displayGeometry.size.width - 8 * 2, // the text's .padding(.horizontal, 8)
                baseResultFontSize: baseResultFontSize,
                baseOperationFontSize: baseBasicFontSize,
                spacing: displaySpacing,
                textScale: textScale
            )
            let resultFontSize = fontSizes.result
            let basicFontSize = fontSizes.operation
            let resultLineHeight = resultFontSize * 1.12
            let basicRowHeight = max(baseBasicRowHeight, basicFontSize * 1.32)
            let measuredOperationHeight = max(operationTextMeasuredHeight, basicFontSize * 1.3)
            let operationOffsetY = operationContentOffsetY(
                operationHeight: measuredOperationHeight,
                resultLineHeight: resultLineHeight,
                spacing: displaySpacing,
                availableHeight: contentHeight
            )
            let resultBottom = measuredOperationHeight + displaySpacing + resultLineHeight + operationOffsetY
            let basicOpacity = basicLabelOpacity(
                baseOpacity: basicBaseOpacity,
                resultBottom: resultBottom,
                availableHeight: contentHeight,
                basicHeight: basicRowHeight
            )

            ZStack(alignment: .bottomLeading) {
                VStack(alignment: .trailing, spacing: displaySpacing) {
                    DisplayRichText.text(
                        viewModel.presentedOperationLine(viewModel.expressionDisplay),
                        styled: viewModel.isMeasurementMode && !viewModel.isErrorState,
                        fontSize: basicFontSize,
                        unitScale: DisplayRichText.operationUnitScale
                    )
                        .font(EnterCalcFont.appFont(size: basicFontSize))
                        .repeatingDecimalBars()
                        .foregroundStyle(colorScheme == .dark ? fadedForeground : Color.black)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .background(
                            GeometryReader { operationGeometry in
                                Color.clear
                                    .onAppear {
                                        updateOperationTextMeasuredHeight(operationGeometry.size.height)
                                    }
                                    .onChange(of: operationGeometry.size.height) { _, newHeight in
                                        updateOperationTextMeasuredHeight(newHeight)
                                    }
                            }
                        )

                    if viewModel.canDirectlyEditDisplay {
                        EditableDisplayResultText(
                            text: viewModel.display,
                            fontSize: resultFontSize,
                            foregroundColor: colorScheme == .dark ? primaryForeground : Color.black,
                            minScaleFactor: 0.15,
                            caretBoundaryIndex: viewModel.displayEditCaretBoundaryIndex,
                            caretColor: colorScheme == .dark ? primaryForeground : Color.black,
                            onTapBoundary: { boundaryIndex in
                                viewModel.setDisplayEditCursor(displayBoundaryIndex: boundaryIndex)
                            }
                        )
                        .frame(maxWidth: .infinity, minHeight: resultLineHeight, maxHeight: resultLineHeight, alignment: .trailing)
                        .layoutPriority(1)
                    } else {
                        DisplayRichText.text(
                            viewModel.display,
                            styled: viewModel.isMeasurementMode && !viewModel.isErrorState,
                            fontSize: resultFontSize,
                            unitScale: DisplayRichText.unitScale
                        )
                            .font(EnterCalcFont.appFont(size: resultFontSize))
                            .foregroundStyle(colorScheme == .dark ? primaryForeground : Color.black)
                            .frame(maxWidth: .infinity, minHeight: resultLineHeight, maxHeight: resultLineHeight, alignment: .trailing)
                            .lineLimit(1)
                            .allowsTightening(true)
                            .minimumScaleFactor(0.15)
                            .layoutPriority(1)
                    }
                }
                .offset(y: operationOffsetY)
                .frame(maxWidth: .infinity, maxHeight: contentHeight, alignment: .topTrailing)
                .clipped()
                // One VoiceOver element for the operation line and the result
                // (#145); the mode picker and VAT and TIP stay separate.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(macLocalized(DisplaySpeech.labelKey, bundle: currentLocalizationBundle)))
                .accessibilityValue(Text(DisplaySpeech.value(for: viewModel.displaySpeechState, localize: speechLocalize)))
                .accessibilityHint(Text(macLocalized(DisplaySpeech.hintKey, bundle: currentLocalizationBundle)))
                .accessibilityAddTraits(.updatesFrequently)
                .accessibilityAction {
                    copyDisplayToPasteboardWithFlash()
                }
                .accessibilityAction(named: Text(macLocalized("history.copyOperation", bundle: currentLocalizationBundle))) {
                    copyCurrentOperationToPasteboard()
                }

                memoryControls(opacity: basicOpacity)
            }
            .padding(.top, 8)
            .padding(.horizontal, 8)
            .padding(.bottom, 3)
        }
        .background {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(displayHover ? panelColor : surfaceColor)
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            LinearGradient(
                                stops: colorScheme == .dark
                                    ? [
                                        .init(color: Color.white.opacity(0.10), location: 0.0),
                                        .init(color: Color.white.opacity(0.16), location: 0.5),
                                        .init(color: Color.white.opacity(0.10), location: 1.0)
                                    ]
                                    : [
                                        .init(color: Color.white.opacity(0.26), location: 0.0),
                                        .init(color: Color.white.opacity(0.56), location: 0.5),
                                        .init(color: Color.white.opacity(0.26), location: 1.0)
                                    ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                }
                .overlay {
                    if colorScheme != .dark {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(
                                LinearGradient(
                                    stops: [
                                        .init(color: Color.white.opacity(0.0), location: 0.20),
                                        .init(color: Color.white.opacity(0.08), location: 0.31),
                                        .init(color: Color.white.opacity(0.42), location: 0.33),
                                        .init(color: Color.white.opacity(0.18), location: 0.338),
                                        .init(color: Color.white.opacity(0.06), location: 0.42),
                                        .init(color: Color.white.opacity(0.0), location: 0.56)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )

                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color.white.opacity(0.38), lineWidth: 0.8)
                    } else {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color.white.opacity(0.12), lineWidth: 0.6)
                    }
                }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(palette.buttonBorder, lineWidth: colorScheme == .dark ? 0 : 1)
        )
        .contextMenu {
            Button {
                copyCurrentResultToPasteboard()
            } label: {
                Label(macLocalized("copy", bundle: currentLocalizationBundle), systemImage: "doc.on.doc")
            }
            Button {
                copyCurrentOperationToPasteboard()
            } label: {
                Label(macLocalized("history.copyOperation", bundle: currentLocalizationBundle), systemImage: "doc.on.doc")
            }
            .disabled(!viewModel.hasOperationToCopy)
            Button {
                viewModel.pasteFromPasteboard()
            } label: {
                Label(macLocalized("paste", bundle: currentLocalizationBundle), systemImage: "doc.on.clipboard")
            }
        }
        .onHover { hovering in
              displayHover = hovering
              if hovering { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
        .onTapGesture {
            if viewModel.isDirectlyEditingDisplay {
                viewModel.clearDisplayEditCursor()
                return
            }
            copyDisplayToPasteboardWithFlash()
        }
        .overlay {
            if flashCopy {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(colorScheme == .dark ? 0.15 : 0.25))
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        // Announces the result after Enter, an error, or "Cleared" after AC,
        // since VoiceOver's focus stays on the key or keyboard (#145). Typing
        // is not announced. Every input path ends up here: keys, the keyboard
        // and the menus.
        .onChange(of: viewModel.displaySpeechState) { before, after in
            if let actionAnnouncedAt, Date().timeIntervalSince(actionAnnouncedAt) < 0.5 {
                self.actionAnnouncedAt = nil
                return
            }
            guard let announcement = DisplaySpeech.announcement(from: before, to: after, localize: speechLocalize) else {
                return
            }
            announceForVoiceOver(DisplaySpeech.text(for: announcement, localize: speechLocalize))
        }
    }

    /// Looks a key up in this window's language, for `DisplaySpeech`.
    private func speechLocalize(_ key: String) -> String {
        macLocalized(key, bundle: currentLocalizationBundle)
    }

    /// Spoken by VoiceOver when it is running; ignored otherwise.
    private func announceForVoiceOver(_ text: String) {
        guard NSWorkspace.shared.isVoiceOverEnabled,
              let window = windowReference ?? NSApp.keyWindow else {
            return
        }
        NSAccessibility.post(
            element: window,
            notification: .announcementRequested,
            userInfo: [
                .announcement: text,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
        )
    }

    private func copyDisplayToPasteboardWithFlash() {
        viewModel.clearDisplayEditCursor()
        viewModel.copyToPasteboard()
        showCopiedToast()
        announceForVoiceOver(macLocalized("copy.copied", bundle: currentLocalizationBundle))
        if reduceMotionEnabled {
            flashCopy = true
        } else {
            withAnimation(.easeOut(duration: 0.1)) {
                flashCopy = true
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            if reduceMotionEnabled {
                flashCopy = false
            } else {
                withAnimation(.easeOut(duration: 0.1)) {
                    flashCopy = false
                }
            }
        }
    }

    private func copyCurrentResultToPasteboard() {
        viewModel.clearDisplayEditCursor()
        viewModel.copyToPasteboard()
        showCopiedToast()
    }

    private func copyCurrentOperationToPasteboard() {
        guard viewModel.hasOperationToCopy else { return }
        viewModel.clearDisplayEditCursor()
        viewModel.copyOperationToPasteboard()
        showCopiedToast()
    }

    private func copyHistoryEntryOperationToPasteboard(_ entry: HistoryEntry) {
        viewModel.clearDisplayEditCursor()
        viewModel.copyOperationToPasteboard(entry)
        showCopiedToast()
    }

    private func showCopiedToast() {
        copyToastDismissWorkItem?.cancel()

        if !showCopyToast {
            if reduceMotionEnabled {
                showCopyToast = true
            } else {
                withAnimation(.easeOut(duration: 0.18)) {
                    showCopyToast = true
                }
            }
        }

        let dismissWorkItem = DispatchWorkItem {
            if reduceMotionEnabled {
                showCopyToast = false
            } else {
                withAnimation(.easeOut(duration: 0.5)) {
                    showCopyToast = false
                }
            }
            copyToastDismissWorkItem = nil
        }

        copyToastDismissWorkItem = dismissWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: dismissWorkItem)
    }

    private var copiedToast: some View {
        Text(macLocalized("copy.copied", bundle: currentLocalizationBundle))
            .font(EnterCalcFont.appFont(size: 14))
            .foregroundStyle(palette.textPrimary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.14 : 0.22), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.12), radius: 12, y: 6)
            .allowsHitTesting(false)
    }

    /// The mode name, as a native menu of every mode with the current one
    /// checked (#142).
    private func modePicker(opacity: Double) -> some View {
        let current = CalculatorMode.current(for: viewModel)
        return Menu {
            // One checkmark item per mode. (An inline Picker's title is an
            // extra menu item, so VoiceOver counted three options, #145.)
            ForEach(CalculatorMode.allCases) { mode in
                Toggle(isOn: Binding(get: { current == mode }, set: { _ in selectMode(mode) })) {
                    Label { Text(macLocalized(mode.localizationKey, bundle: currentLocalizationBundle)) } icon: { mode.image }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(macLocalized(current.localizationKey, bundle: currentLocalizationBundle))
                    .font(EnterCalcFont.appFont(size: modeLabelFontSize))
                    .lineLimit(1)
                    .contentTransition(.opacity)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: modeLabelFontSize * 0.55, weight: .semibold))
                    // Decoration: the menu is one element named "Mode".
                    .accessibilityHidden(true)
            }
            .foregroundStyle(primaryForeground.opacity(opacity))
            .modeControlsAnimation(value: current)
            // Room for the keyboard focus ring, which is drawn inside the
            // control's edge, clear of the text.
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .contentShape(Rectangle())
        }
        // Drawn as the SwiftUI label above: the chevrons follow the name, as
        // on iPhone and iPad (#183). The borderless menu style turned the
        // label into an AppKit button title and image, put the image first,
        // and drew its own text colour and inner margin.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(macLocalized("calculator.mode.picker.hint", bundle: currentLocalizationBundle))
        .accessibilityLabel(Text(macLocalized("calculator.mode.menu", bundle: currentLocalizationBundle)))
        .accessibilityValue(Text(macLocalized(current.localizationKey, bundle: currentLocalizationBundle)))
        .accessibilityHint(Text(macLocalized("calculator.mode.picker.hint", bundle: currentLocalizationBundle)))
        // Space moves to the next mode (#164); a menu cannot be opened from
        // the keyboard here. Out of the Tab order while a pane is open (#145).
        .keyboardPressable(cornerRadius: 4) {
            let modes = CalculatorMode.allCases
            let index = modes.firstIndex(of: current) ?? 0
            selectMode(modes[(index + 1) % modes.count])
        }
        .keyboardNavigable(!isKeypadCovered)
    }

    /// Says which window this is and what it shows when it comes to the
    /// front (#145): "Window 2, $1.55 shown". Only with more than one window
    /// open, where it tells them apart.
    private func announceWindow() {
        guard let windowOrdinal, MacWindowNumbers.openCount > 1 else { return }
        // Becoming key and getting its window reference can both fire for one
        // arrival; say it once.
        if let last = windowAnnouncedAt, Date().timeIntervalSince(last) < 1 { return }
        windowAnnouncedAt = Date()
        // After VoiceOver has read the window's own title.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            // Only if this window is still the one in front: the
            // announcement goes to the key window.
            guard windowReference?.isKeyWindow == true, MacWindowNumbers.openCount > 1 else { return }
            VoiceOver.announce(DisplaySpeech.instanceAnnouncement(
                number: windowOrdinal,
                isWindow: true,
                state: viewModel.displaySpeechState,
                localize: speechLocalize
            ))
        }
    }

    private func selectMode(_ mode: CalculatorMode) {
        guard CalculatorMode.current(for: viewModel) != mode else { return }
        withAnimation(ModeControlsTransition.animation) {
            mode.select(on: viewModel, currencySymbol: windowSettings.currencySymbol)
        }
        // "Now in Currency mode" (#145).
        VoiceOver.announce(String(
            format: speechLocalize("a11y.announce.mode"),
            speechLocalize(mode.localizationKey)
        ))
    }

    /// A pane or the function-key chooser is over the keypad.
    private var isKeypadCovered: Bool {
        activeOverlay != nil || functionChooser != nil
    }

    /// Settings or the function-key chooser covers the whole window.
    private var isWholeCalculatorCovered: Bool {
        activeOverlay == .settings || functionChooser != nil
    }

    /// A pane's name in this window's language, for VoiceOver.
    private func paneTitle(_ key: String) -> String {
        speechLocalize(key)
    }

    /// "Rounding closed", for VoiceOver when a pane closes.
    private func paneClosed(_ titleKey: String) -> String {
        String(format: speechLocalize("a11y.pane.closed"), speechLocalize(titleKey))
    }

    // The mode name follows the text size (#148); the row grows to fit it. The
    // VAT and TIP buttons keep their size.
    private var modeLabelFontSize: CGFloat {
        12 * macTextScale(storedTextSize, for: .body, baseline: 13)
    }

    private func memoryControls(opacity: Double) -> some View {
        let showsCurrencyTools = viewModel.activeCurrencySymbol != nil
        let showsMeasurementTools = viewModel.isMeasurementMode
        return HStack(spacing: 6) {
            modePicker(opacity: opacity)
                // Its focus-ring padding, taken back so the name starts at
                // the display's content edge.
                .padding(.leading, -5)

            Spacer(minLength: 4)

            ZStack(alignment: .trailing) {
                HStack(spacing: 6) {
                    currencyToolButton(titleKey: "currency.vat.short", pane: .vat, opacity: opacity)
                    currencyToolButton(titleKey: "currency.tip.short", pane: .tip, opacity: opacity)
                }
                .modeControl(visible: showsCurrencyTools)

                // Measure mode's one control: the result unit (#139).
                currencyToolButton(titleKey: "measure.unit.short", pane: .unit, opacity: opacity)
                    .modeControl(visible: showsMeasurementTools)
            }
        }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: max(16, modeLabelFontSize * 1.32), alignment: .leading)
            // The clip reaches the 5 points the picker hangs out on the
            // left, so its focus ring keeps its left edge.
            .padding(.leading, 5)
            .clipped()
            .padding(.leading, -5)
            .animation(reduceMotionEnabled ? nil : .easeInOut(duration: 0.18), value: opacity)
            .anchorPreference(
                key: MemoryControlsBoundsKey.self,
                value: .bounds,
                transform: { $0 }
            )
    }

    private func updateOperationTextMeasuredHeight(_ height: CGFloat) {
        let normalizedHeight = max(0, height)
        guard abs(operationTextMeasuredHeight - normalizedHeight) > 0.5 else { return }
        operationTextMeasuredHeight = normalizedHeight
    }

    private func operationContentOffsetY(
        operationHeight: CGFloat,
        resultLineHeight: CGFloat,
        spacing: CGFloat,
        availableHeight: CGFloat
    ) -> CGFloat {
        min(0, availableHeight - (operationHeight + spacing + resultLineHeight))
    }

    private func basicLabelOpacity(
        baseOpacity: Double,
        resultBottom: CGFloat,
        availableHeight: CGFloat,
        basicHeight: CGFloat
    ) -> Double {
        let clampedBasicHeight = max(1, basicHeight)
        let basicTop = availableHeight - clampedBasicHeight
        let overlap = max(0, resultBottom - basicTop)
        let visibility = max(0, min(1, 1 - Double(overlap / clampedBasicHeight)))
        return baseOpacity * visibility
    }

    private var keypadArea: some View {
        keypadGrid
            .unitRowLayoutAnimation(showing: viewModel.isMeasurementMode, reduceMotion: reduceMotionEnabled)
    }

    // MARK: - Function key chooser

    func openFunctionChooser(for slot: CalculatorFunctionSlot, anchor: CGRect, dragging: Bool) {
        DebugLog.emit("functionKeys", "chooser opened for \(slot.rawValue)")
        withAnimation(reduceMotionEnabled ? nil : .easeOut(duration: 0.14)) {
            functionChooser = FunctionKeyChooserSession(
                slot: slot,
                anchor: anchor,
                dragLocation: dragging ? CGPoint(x: anchor.midX, y: anchor.midY) : nil
            )
        }
    }

    func highlightFunctionChooserOption(_ function: CalculatorFunctionKey?) {
        guard functionChooser?.highlighted != function else { return }
        functionChooser?.highlighted = function
    }

    func moveFunctionChooserHighlight(by offset: Int) {
        guard let session = functionChooser,
              let next = session.highlight(movedBy: offset, assignments: functionKeyAssignments) else { return }
        highlightFunctionChooserOption(next)
        VoiceOver.announce(session.spokenOption(
            next,
            assignments: functionKeyAssignments,
            label: { functionKeyLabel($0) },
            localize: speechLocalize
        ))
    }

    func commitFunctionChooser(_ function: CalculatorFunctionKey) {
        guard let session = functionChooser else { return }
        updateWindowSettings { $0.functionKeyAssignments.assign(function, to: session.slot) }
        VoiceOver.announce(String(format: speechLocalize("a11y.selected"), functionKeyLabel(function)))
        // The choice says it all; no "Edit Action closed" after it.
        VoiceOver.suppressNextPaneClosure()
        // The accessibility tree exposes no readable label for these keys, so
        // this is the only way QA can confirm which function landed where.
        DebugLog.emit("functionKeys", "\(session.slot.rawValue) = \(function.rawValue); layout = \(describeFunctionKeyLayout())")
        dismissFunctionChooser()
    }

    func describeFunctionKeyLayout() -> String {
        let assignments = functionKeyAssignments
        return CalculatorFunctionSlot.allCases
            .map { "\($0.rawValue):\(assignments[$0].rawValue)" }
            .joined(separator: " ")
    }

    /// The chooser's trash, once confirmed: every changeable key goes back to
    /// its original action (#131).
    func resetFunctionKeys() {
        updateWindowSettings { $0.functionKeyAssignments = .default }
        DebugLog.emit("functionKeys", "reset; layout = \(describeFunctionKeyLayout())")
        dismissFunctionChooser()
    }

    /// Takes the chooser away at once, on the next turn of the run loop.
    ///
    /// A fade-out kept the full-window scrim in the view tree while it ran,
    /// and removing it from inside the click that closed it (an option, the
    /// trash, the close button) could leave SwiftUI treating that click as
    /// still in progress: every later click in the window, right-clicks for
    /// the Edit menu included, went nowhere until the window lost focus and
    /// came back (#131). Waiting for the click to finish, and removing the
    /// chooser outright, leaves nothing behind to catch clicks.
    func dismissFunctionChooser() {
        DispatchQueue.main.async {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                functionChooser = nil
            }
        }
    }

    @ViewBuilder
    var functionChooserOverlay: some View {
        if let session = functionChooser {
            ZStack {
                // Dims the calculator like the rounding, VAT and Tip panes
                // (#131), and a click on it closes the chooser.
                Color.black.opacity(overlayScrimOpacity)
                    .contentShape(Rectangle())
                    .onTapGesture { dismissFunctionChooser() }
                    .accessibilityHidden(true)

                CalculatorFunctionKeyChooser(
                    session: session,
                    assignments: functionKeyAssignments,
                    palette: palette,
                    currencySymbol: windowSettings.currencySymbol,
                    title: macLocalized("functionKey.chooser.title", bundle: currentLocalizationBundle),
                    closeLabel: macLocalized("currency.tool.close", bundle: currentLocalizationBundle),
                    resetLabels: FunctionKeyResetLabels(
                        button: macLocalized("functionKey.reset", bundle: currentLocalizationBundle),
                        title: macLocalized("functionKey.reset.title", bundle: currentLocalizationBundle),
                        message: macLocalized("functionKey.reset.message", bundle: currentLocalizationBundle),
                        confirm: macLocalized("functionKey.reset.confirm", bundle: currentLocalizationBundle),
                        cancel: macLocalized("functionKey.reset.cancel", bundle: currentLocalizationBundle)
                    ),
                    isConfirmingReset: Binding(
                        get: { functionChooser?.isConfirmingReset ?? false },
                        set: { functionChooser?.isConfirmingReset = $0 }
                    ),
                    optionHint: macLocalized("a11y.functionKey.hint", bundle: currentLocalizationBundle),
                    closedAnnouncement: paneClosed("functionKey.chooser.title"),
                    label: { functionKeyLabel($0) },
                    onHighlight: { highlightFunctionChooserOption($0) },
                    onCommit: { commitFunctionChooser($0) },
                    onClose: { dismissFunctionChooser() },
                    onReset: { resetFunctionKeys() }
                )
            }
            .transition(.asymmetric(insertion: .opacity, removal: .identity))
        }
    }

    /// The key height for the keypad. Basic keeps the sizing it always had;
    /// Measure's unit row (#139) takes its height and spacing out of the
    /// keys, so the keypad ends where Basic's does instead of pushing into
    /// the bottom padding. Small rows are a third of a key, at least 16 pt.
    static func keypadCellHeight(availableHeight: CGFloat, spacing: CGFloat, showsUnitRow: Bool) -> CGFloat {
        let basicRows: CGFloat = 5 + 1 / 3.0
        let basicCell = (availableHeight - spacing * (basicRows - 1)) / basicRows
        guard showsUnitRow else { return basicCell }

        // Height the Basic stack actually lays out: five keys, one small row,
        // four gaps between keys, and the small row's gap and bottom padding.
        func stackHeight(cell: CGFloat, smallRows: CGFloat) -> CGFloat {
            5 * cell + smallRows * max(16, cell / 3) + spacing * (4 + 2 + (smallRows - 1))
        }
        let target = stackHeight(cell: basicCell, smallRows: 1)
        let fixedSpacing = spacing * 7
        let proportional = (target - fixedSpacing) / (5 + 2 / 3.0)
        if proportional / 3 >= 16 { return max(0, proportional) }
        return max(0, (target - fixedSpacing - 2 * 16) / 5)
    }

    private var keypadGrid: some View {
        GeometryReader { geo in
            // Five key rows plus the action row at a third of a key's height,
            // and Measure mode's unit row (#139) the same height again.
            let spacing: CGFloat = 4
            let availableHeight = max(geo.size.height, spacing * 5 + 5 + 1 / 3.0)
            let cellHeight = Self.keypadCellHeight(
                availableHeight: availableHeight,
                spacing: spacing,
                showsUnitRow: viewModel.isMeasurementMode
            )
            let buttons = basicKeypadButtons()
            let compactActionHeight = max(16, cellHeight / 3)
            let compactButtons = compactActionRowButtons()
            let unitButtons = compactActionRowButtons(slots: CalculatorFunctionSlot.unitRowSlots)

            VStack(spacing: spacing) {
                // Six unit keys in the accent colour, each attaching its unit
                // to the value being typed. Right-click one, like any function
                // key, to choose another unit.
                if viewModel.isMeasurementMode {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: unitButtons.count), spacing: spacing) {
                        ForEach(unitButtons.indices, id: \.self) { index in
                            let button = unitButtons[index]
                            CompactActionButton(
                                slot: button.slot,
                                function: button.function,
                                currencySymbol: windowSettings.currencySymbol,
                                accessibilityLabel: button.accessibilityLabel,
                                changeActionName: macLocalized("functionKey.change", bundle: currentLocalizationBundle),
                                editActionName: macLocalized("functionKey.edit", bundle: currentLocalizationBundle),
                                holdHint: macLocalized("functionKey.hint.mac", bundle: currentLocalizationBundle),
                                isBare: false,
                                height: compactActionHeight,
                                disabled: false,
                                isConfigurable: true,
                                palette: palette,
                                action: { button.action?() },
                                onChooserOpen: { slot, anchor, dragging in
                                    openFunctionChooser(for: slot, anchor: anchor, dragging: dragging)
                                },
                                isHighlighted: true
                            )
                        }
                    }
                    .transition(UnitRowTransition.row(reduceMotion: reduceMotionEnabled))
                }

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: max(compactButtons.count, 1)), spacing: spacing) {
                    ForEach(compactButtons.indices, id: \.self) { index in
                        let button = compactButtons[index]
                        CompactActionButton(
                            slot: button.slot,
                            function: button.function,
                            currencySymbol: windowSettings.currencySymbol,
                            accessibilityLabel: button.accessibilityLabel,
                            changeActionName: macLocalized("functionKey.change", bundle: currentLocalizationBundle),
                            editActionName: macLocalized("functionKey.edit", bundle: currentLocalizationBundle),
                            holdHint: macLocalized("functionKey.hint.mac", bundle: currentLocalizationBundle),
                            isBare: button.isBare,
                            height: compactActionHeight,
                            disabled: button.action == nil,
                            isConfigurable: true,
                            palette: palette,
                            action: { button.action?() },
                            onChooserOpen: { slot, anchor, dragging in
                                openFunctionChooser(for: slot, anchor: anchor, dragging: dragging)
                            },
                            isHighlighted: isModeKeyLit(button.function)
                        )
                    }
                }
                .padding(.bottom, spacing)

                let buttonRows = groupedKeypadRows(from: buttons)
                let cellWidth = max(0, (geo.size.width - spacing * 3) / 4)

                VStack(spacing: spacing) {
                    ForEach(buttonRows.indices, id: \.self) { rowIndex in
                        let row = buttonRows[rowIndex]
                        HStack(spacing: spacing) {
                            ForEach(row.indices, id: \.self) { buttonIndex in
                                let button = row[buttonIndex]
                                CalculatorButton(
                                    title: button.title,
                                    kind: button.kind,
                                    height: cellHeight,
                                    disablesButtonSound: windowSettings.disablesButtonSound,
                                    action: {
                                        // Function keys announce themselves
                                        // in `performFunction`.
                                        if button.slot == nil {
                                            speakKeyPress(DisplaySpeech.spokenKey(button.title, localize: speechLocalize))
                                        }
                                        button.action()
                                    },
                                    enabled: button.enabled,
                                    palette: palette,
                                    symbolName: button.symbolName,
                                    accessibilityLabelOverride: button.accessibilityLabel,
                                    slot: button.slot,
                                    changeActionName: macLocalized("functionKey.change", bundle: currentLocalizationBundle),
                                    editActionName: macLocalized("functionKey.edit", bundle: currentLocalizationBundle),
                                    holdHint: macLocalized("functionKey.hint.mac", bundle: currentLocalizationBundle),
                                    onChooserOpen: { slot, anchor, dragging in
                                        openFunctionChooser(for: slot, anchor: anchor, dragging: dragging)
                                    },
                                    operatorRevealProgress: operatorRevealProgress,
                                    operatorAnimFadeOpacity: operatorAnimFadeOpacity,
                                    reduceMotionEnabled: reduceMotionEnabled,
                                    isHighlighted: button.slot.map { isModeKeyLit(functionKeyAssignments[$0]) } == true
                                )
                                    .frame(width: cellWidth * CGFloat(button.columnSpan) + spacing * CGFloat(button.columnSpan - 1))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func groupedKeypadRows(from buttons: [ButtonItem], columns: Int = 4) -> [[ButtonItem]] {
        var rows: [[ButtonItem]] = []
        var currentRow: [ButtonItem] = []
        var usedColumns = 0

        for button in buttons {
            let span = max(1, min(columns, button.columnSpan))
            if usedColumns + span > columns && !currentRow.isEmpty {
                rows.append(currentRow)
                currentRow = []
                usedColumns = 0
            }

            currentRow.append(button)
            usedColumns += span

            if usedColumns == columns {
                rows.append(currentRow)
                currentRow = []
                usedColumns = 0
            }
        }

        if !currentRow.isEmpty {
            rows.append(currentRow)
        }

        return rows
    }

    private func keypadResizeHandle(defaultKeypadHeight: CGFloat, height: CGFloat) -> some View {
        let handleColor = palette.textSecondary.opacity(colorScheme == .dark ? 0.31 : 0.225)
        let lineColor = handleColor
        let dragGesture = DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                if !isResizingKeypadHeight {
                    keypadResizeGestureStartMultiplier = activeKeypadHeightMultiplier()
                    isResizingKeypadHeight = true
                }

                let delta = Double(verticalLockedTranslation(value) / max(defaultKeypadHeight, 1))
                let newMultiplier = min(max(keypadResizeGestureStartMultiplier - delta, 0.5), 1.0)
                liveKeypadHeightMultiplier = newMultiplier
            }
            .onEnded { _ in
                let finalMultiplier = activeKeypadHeightMultiplier()
                updateWindowSettings { $0.keypadHeightMultiplier = finalMultiplier }
                isResizingKeypadHeight = false
                liveKeypadHeightMultiplier = nil
            }

        return ZStack {
            RoundedRectangle(cornerRadius: 0.5, style: .continuous)
                .fill(lineColor)
                .frame(height: isResizingKeypadHeight ? 2 : 1)
                .padding(.horizontal, outerHorizontalPadding + 24)

            Image(systemName: "arrow.up.arrow.down")
                .font(EnterCalcFont.appFont(size: 9))
                .foregroundStyle(handleColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule(style: .continuous)
                    .fill(surfaceColor)
                )
        }
        .offset(y: -2)
        .frame(maxWidth: .infinity)
        .frame(height: max(height, 36))
        .contentShape(Rectangle())
        .highPriorityGesture(dragGesture)
        .onHover { hovering in
            keypadResizeHover = hovering
            if hovering || isResizingKeypadHeight {
                NSCursor.resizeUpDown.set()
            } else {
                NSCursor.arrow.set()
            }
        }
        .onChange(of: isResizingKeypadHeight) { _, isResizing in
            if isResizing || keypadResizeHover {
                NSCursor.resizeUpDown.set()
            } else {
                NSCursor.arrow.set()
            }
        }
        .accessibilityLabel(Text(macLocalized("a11y.resize.keypad", bundle: currentLocalizationBundle)))
        .accessibilityHint(Text(macLocalized("a11y.resize.keypad.hint", bundle: currentLocalizationBundle)))
    }

    private func historyOverlay(defaultHeight: CGFloat, windowHeight: CGFloat, panelHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            historyOverlayHeader(defaultHeight: defaultHeight, windowHeight: windowHeight)

            if viewModel.history.isEmpty {
                if didClearHistoryOverlay {
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text(macLocalized("history.empty", bundle: currentLocalizationBundle))
                        .font(EnterCalcFont.appFont(size: 15 * effectiveHistoryTextScale))
                        .foregroundStyle(fadedForeground)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(viewModel.history) { entry in
                            HistoryEntryRow(
                                entry: entry,
                                primaryForeground: primaryForeground,
                                fadedForeground: fadedForeground,
                                tileBackground: memoryOverlayRowHoverColor,
                                textScale: effectiveHistoryTextScale,
                                onSelect: {
                                    viewModel.reuse(entry)
                                    closeHistoryOverlay()
                                },
                                onCopyOperation: {
                                    copyHistoryEntryOperationToPasteboard(entry)
                                },
                                presentLine: { viewModel.presentedHistoryLine($1, for: $0) }
                            )
                        }
                    }
                    .padding(.top, 2)
                    .padding(.leading, 12)
                    .padding(.trailing, 12)
                    .padding(.bottom, 8)
                }
            }
        }
        .padding(.horizontal, 5)
        .padding(.top, 0)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .top)
        .background(memoryOverlayBackgroundColor)
        .clipShape(
            UnevenRoundedRectangle(
                topLeadingRadius: 10,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: 10,
                style: .continuous
            )
        )
        .padding(.horizontal, -8)
        .padding(.bottom, -8)
        .onChange(of: viewModel.history.isEmpty) { _, isEmpty in
            if !isEmpty {
                didClearHistoryOverlay = false
            }
        }
        .frame(height: panelHeight, alignment: .top)
    }

    private func historyOverlayHeader(defaultHeight: CGFloat, windowHeight: CGFloat) -> some View {
        let headerControlSize: CGFloat = 32

        return ZStack {
            historyOverlayResizeHandle(defaultHeight: defaultHeight, windowHeight: windowHeight)

            HStack(spacing: 0) {
                if !viewModel.history.isEmpty {
                    floatingHistoryActionButton
                } else {
                    Color.clear
                        .frame(width: headerControlSize, height: headerControlSize)
                }

                Spacer(minLength: 0)
                floatingHistoryCloseButton
            }
        }
        .frame(height: headerControlSize)
    }

    private var floatingHistoryCloseButton: some View {
        Button {
            closeHistoryOverlay()
        } label: {
            Image(systemName: "xmark")
                .frame(width: 16, height: 16, alignment: .center)
                .padding(8)
                .background(historyCloseHover ? palette.headerHover : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(KeyboardPlainButtonStyle(cornerRadius: 7, borderless: true))
        .foregroundStyle(palette.textSecondary)
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .help(macLocalized("close", bundle: currentLocalizationBundle))
        .accessibilityLabel(Text(macLocalized("close", bundle: currentLocalizationBundle)))
        .onHover { hovering in
            historyCloseHover = hovering
        }
    }

    private var floatingHistoryActionButton: some View {
        Button {
            if viewModel.history.isEmpty {
                withAnimation {
                    if usesCompactHistoryOverlay {
                        toggleHistoryOverlay()
                    } else {
                        handleHistoryToggle()
                    }
                    storeWindowSize()
                }
            } else {
                if usesCompactHistoryOverlay {
                    clearHistoryAfterClosingOverlay()
                } else {
                    didClearHistoryOverlay = true
                    viewModel.clearHistory()
                }
            }
        } label: {
            Image(systemName: "trash")
                .frame(width: 16, height: 16, alignment: .center)
                .padding(8)
                .background(historyTrashHover ? palette.headerHover : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(KeyboardPlainButtonStyle(cornerRadius: 7, borderless: true))
        .foregroundStyle(palette.textSecondary)
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .help(macLocalized("history.clear", bundle: currentLocalizationBundle))
        .accessibilityLabel(Text(macLocalized("history.clear", bundle: currentLocalizationBundle)))
        .onHover { hovering in
            historyTrashHover = hovering
            if hovering {
                NSCursor.disappearingItem.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    private func historyOverlayResizeHandle(defaultHeight: CGFloat, windowHeight: CGFloat) -> some View {
        let accentColor = palette.foregroundAccent
        let handleColor = isResizingHistoryOverlay ? accentColor : palette.textSecondary.opacity(colorScheme == .dark ? 0.7 : 0.42)
        let lineColor = handleColor
        let dragGesture = DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                let maximumHeight = maximumHistoryOverlayHeight(windowHeight: windowHeight)
                let minimumHeight = minimumHistoryOverlayHeight(maximumHeight: maximumHeight)

                if !isResizingHistoryOverlay {
                    historyOverlayResizeStartHeight = resolvedHistoryOverlayHeight(defaultHeight: defaultHeight, windowHeight: windowHeight)
                    isResizingHistoryOverlay = true
                }

                let proposedHeight = historyOverlayResizeStartHeight - verticalLockedTranslation(value)
                historyOverlayHeight = roundedHistoryOverlayHeight(min(max(proposedHeight, minimumHeight), maximumHeight))
            }
            .onEnded { _ in
                let maximumHeight = maximumHistoryOverlayHeight(windowHeight: windowHeight)
                let minimumHeight = minimumHistoryOverlayHeight(maximumHeight: maximumHeight)
                let resolvedHeight = resolvedHistoryOverlayHeight(defaultHeight: defaultHeight, windowHeight: windowHeight)
                if abs(resolvedHeight - minimumHeight) < 1 {
                    historyOverlayHeight = nil
                    persistHistoryOverlayHeight(nil)
                } else {
                    persistHistoryOverlayHeight(resolvedHeight)
                }
                isResizingHistoryOverlay = false
            }

        let handleBackground = memoryOverlayBackgroundColor
        let handleWidth: CGFloat = 116

        let handle = ZStack {
            RoundedRectangle(cornerRadius: 0.5, style: .continuous)
                .fill(lineColor)
                .frame(width: handleWidth)
                .frame(height: isResizingHistoryOverlay ? 2 : 1)

            Image(systemName: "arrow.up.arrow.down")
                .font(EnterCalcFont.appFont(size: 9))
                .foregroundStyle(handleColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule(style: .continuous)
                        .fill(handleBackground)
                )
        }
        .frame(width: handleWidth, height: 32)
        .contentShape(Rectangle())
        .highPriorityGesture(dragGesture)
        .onHover { hovering in
            historyResizeHover = hovering
            if hovering || isResizingHistoryOverlay {
                NSCursor.resizeUpDown.set()
            } else {
                NSCursor.arrow.set()
            }
        }
        .onChange(of: isResizingHistoryOverlay) { _, isResizing in
            if isResizing || historyResizeHover {
                NSCursor.resizeUpDown.set()
            } else {
                NSCursor.arrow.set()
            }
        }
        .accessibilityLabel(Text(macLocalized("a11y.resize.history", bundle: currentLocalizationBundle)))
        .accessibilityHint(Text(macLocalized("a11y.resize.history.hint", bundle: currentLocalizationBundle)))

        return handle
    }

    private var settingsOverlay: some View {
        makeSettingsSheet()
            .environment(\.macLocalizationBundle, currentLocalizationBundle)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(memoryOverlayBackgroundColor)
            .clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: 0,
                    bottomLeadingRadius: 10,
                    bottomTrailingRadius: 10,
                    topTrailingRadius: 0,
                    style: .continuous
                )
            )
            .padding(.horizontal, -8)
            .padding(.top, -8)
            .padding(.bottom, -8)
    }

    // The rate in use belongs to this window (or iPad scene) for the session,
    // so changing it in one window never rewrites another window's display.
    // The stored value is only the default a new window starts from.
    private var vatRate: Decimal {
        get { sessionVATRate ?? RateToolPreferences.rate(fromStored: storedVATRate, fallback: VATRateCatalog.defaultRate()) }
        nonmutating set {
            sessionVATRate = newValue
            storedVATRate = RateToolPreferences.storedText(for: newValue)
        }
    }

    private var tipRate: Decimal {
        get { sessionTipRate ?? RateToolPreferences.rate(fromStored: storedTipRate, fallback: RateToolPreferences.defaultTipRate) }
        nonmutating set {
            sessionTipRate = newValue
            storedTipRate = RateToolPreferences.storedText(for: newValue)
        }
    }

    private func ratePresets(defaults: [Decimal], storedOverrides: String) -> RatePresets {
        RatePresets(
            defaults: defaults,
            overrides: RatePresetOverrides(serialized: storedOverrides),
            decimalSeparator: viewModel.numberFormatStyle.decimalSeparator
        )
    }

    private var vatPresets: RatePresets {
        ratePresets(defaults: VATRateCatalog.presets(), storedOverrides: storedVATPresetOverrides)
    }

    private var tipPresets: RatePresets {
        ratePresets(defaults: TipBreakdown.presetRates, storedOverrides: storedTipPresetOverrides)
    }

    /// Saves a long-pressed preset's new value, or restores its default.
    private func editPreset(_ slot: Int, to rate: Decimal?, in presets: RatePresets, store: (String) -> Void) {
        var overrides = presets.overrides
        overrides.set(rate, forSlot: slot, default: presets.defaults.indices.contains(slot) ? presets.defaults[slot] : nil)
        store(overrides.serialized)
    }

    /// Decimals for amounts in the active currency: 2 for most, 0 for the yen.
    private var currencyFractionDigits: Int {
        CurrencyCatalog.fractionDigits(forSymbol: viewModel.activeCurrencySymbol ?? "")
    }

    /// The overlay panes' text scale (#152): the Text Size setting, or the
    /// system's preferred body size when following it.
    private var paneTextScale: CGFloat {
        PaneTextScale.resolved(
            TextSizePreference(storedValue: storedTextSize),
            systemScale: macPreferredTextScale(for: .body, baseline: 13)
        )
    }

    private func vatOverlay() -> some View {
        CurrencyVATPanel(
            value: viewModel.toolBase(for: .vat),
            rate: vatRate,
            presets: vatPresets,
            currencyFractionDigits: currencyFractionDigits,
            isRemoving: vatRemovesTax,
            palette: palette,
            localized: { macLocalized($0, bundle: currentLocalizationBundle) },
            format: { viewModel.formattedCurrencyAmount($0, fractionDigits: currencyFractionDigits) },
            formatRate: { viewModel.formattedValue(RateEntry.roundedForDisplay($0), includingCurrency: false) },
            onRateChange: { vatRate = max($0, 0) },
            rateEditor: rateEditor,
            onPresetEdited: { slot, rate in
                editPreset(slot, to: rate, in: vatPresets) { storedVATPresetOverrides = $0 }
            },
            onDirectionChange: { vatRemovesTax = $0 },
            onResult: { result in
                viewModel.applyLiveToolResult(result, tool: .vat, base: viewModel.toolBase(for: .vat), describedBy: vatSummary())
            },
            onRemove: {
                viewModel.removeLiveToolResult(.vat)
                setActiveOverlay(nil)
            },
            onDismiss: { setActiveOverlay(nil) }
        )
        .modifier(MacToolPaneBackground())
    }

    private func unitOverlay() -> some View {
        MeasurementUnitPanel(
            settings: viewModel.measurementSettings,
            autoUnit: viewModel.measurementAutoUnit,
            power: viewModel.measurementResultPower,
            numberStyle: viewModel.numberFormatStyle,
            palette: palette,
            localized: { macLocalized($0, bundle: currentLocalizationBundle) },
            onChange: applyMeasurementSettings,
            onDismiss: { setActiveOverlay(nil) }
        )
        .modifier(MacToolPaneBackground())
    }

    private func applyMeasurementSettings(_ settings: MeasurementDisplaySettings) {
        viewModel.setMeasurementSettings(settings)
        // Remembered per window (#139).
        updateWindowSettings { $0.measurementSettings = settings.serialized }
    }

    private func tipOverlay() -> some View {
        CurrencyTipPanel(
            bill: viewModel.toolBase(for: .tip),
            rate: tipRate,
            presets: tipPresets,
            currencyFractionDigits: currencyFractionDigits,
            palette: palette,
            localized: { macLocalized($0, bundle: currentLocalizationBundle) },
            format: { viewModel.formattedCurrencyAmount($0, fractionDigits: currencyFractionDigits) },
            formatRate: { viewModel.formattedValue(RateEntry.roundedForDisplay($0), includingCurrency: false) },
            onRateChange: { tipRate = max($0, 0) },
            rateEditor: rateEditor,
            onPresetEdited: { slot, rate in
                editPreset(slot, to: rate, in: tipPresets) { storedTipPresetOverrides = $0 }
            },
            onResult: { result in
                viewModel.applyLiveToolResult(result, tool: .tip, base: viewModel.toolBase(for: .tip), describedBy: tipSummary())
            },
            onTipOff: { viewModel.removeLiveToolResult(.tip, clearingOperationLine: true) },
            onRemove: {
                viewModel.removeLiveToolResult(.tip)
                setActiveOverlay(nil)
            },
            onDismiss: { setActiveOverlay(nil) }
        )
        .modifier(MacToolPaneBackground())
    }

    /// The operation line left behind after a tool writes its result, so the
    /// display says where the number came from.
    private func vatSummary() -> String {
        viewModel.toolOperationLine(
            base: viewModel.toolBase(for: .vat),
            label: macLocalized("currency.vat.short", bundle: currentLocalizationBundle),
            rate: vatRate,
            isRemoving: vatRemovesTax
        )
    }

    private func tipSummary() -> String {
        viewModel.toolOperationLine(
            base: viewModel.toolBase(for: .tip),
            label: macLocalized("currency.tip.short", bundle: currentLocalizationBundle),
            rate: tipRate
        )
    }

    /// Compact outlined pill, deliberately unlike a keypad key: it opens a tool
    /// rather than entering anything.
    /// Closes the VAT or Tip pane, if one is open, before something else
    /// changes the display.
    private func closeToolPane() {
        if activeOverlay == .vat || activeOverlay == .tip {
            setActiveOverlay(nil)
        }
    }

    /// Captures the stored default rates into this window's own state the first
    /// time a pane opens, so another window changing the default can never
    /// change, and live-apply, this window's rate.
    private func seedSessionRates() {
        if sessionVATRate == nil { sessionVATRate = vatRate }
        if sessionTipRate == nil { sessionTipRate = tipRate }
    }

    /// Asks for a review right after a completed calculation, once the usage
    /// gate is met. Unlike iOS there is no idle wait: the Mac prompt is a sheet
    /// on the window rather than a card over the keys. Only in a Mac App Store
    /// copy, only while this window is in front of an active app, and never over
    /// Settings, a pane or a sheet, or right after an error. Deferred a turn so
    /// a pane opening as part of the same press (VAT or Tip over an unfinished
    /// sum) is already open by the time this checks.
    private func requestReviewIfEarned(completedCount: Int) {
        let tracker = ReviewPromptTracker.shared
        guard tracker.recordCompletedCalculations(completedCount, forPage: reviewPageID),
              MacAppStoreInstall.shared.isAppStoreInstall,
              tracker.shouldRequestReview(lastResultWasError: viewModel.isErrorState) else {
            return
        }

        let viewModel = viewModel
        let snapshot = viewModel.reviewPromptIdleSnapshot
        ReviewPromptIdleWait.shared.start(
            after: 0,
            isStillIdle: {
                guard viewModel.reviewPromptIdleSnapshot == snapshot,
                      NSApp.isActive,
                      let window = windowReference,
                      window.isKeyWindow,
                      window.attachedSheet == nil else {
                    return false
                }
                return activeOverlay == nil
            },
            ask: {
                guard tracker.shouldRequestReview(lastResultWasError: viewModel.isErrorState) else {
                    return
                }
                tracker.recordPromptShown()
                requestReview()
            }
        )
    }

    /// Opening VAT or Tip over an unfinished sum (`10 + 5`) presses Enter for
    /// the person first, exactly as the Enter key would: the result, its
    /// history entry and the Enter sound.
    private func pressEnterForPendingCalculation() {
        guard viewModel.hasPendingCalculation else { return }
        MacButtonSoundFeedback.playIfNeeded(disabled: windowSettings.disablesButtonSound, isEnterKey: true)
        viewModel.evaluate()
    }

    private func currencyToolButton(titleKey: String, pane: OverlayPane, opacity: Double) -> some View {
        let isActive = activeOverlay == pane
        return Button {
            if !isActive, pane == .vat || pane == .tip {
                seedSessionRates()
                pressEnterForPendingCalculation()
            }
            setActiveOverlay(isActive ? nil : pane)
        } label: {
            Text(macLocalized(titleKey, bundle: currentLocalizationBundle))
                .font(EnterCalcFont.appFont(size: 11))
                // An open panel's pill is shown as a solid grey pill with white
                // text, matching the iOS inverted pill as it appears behind the
                // panel's scrim. A literal inversion (a light pill with dark
                // text) is unreadable on the Mac's dark display.
                .foregroundStyle(isActive ? Color.white : primaryForeground.opacity(opacity))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isActive ? Color.gray : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(
                            isActive ? Color.gray : palette.textSecondary.opacity(opacity * 0.7),
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(KeyboardPlainButtonStyle(cornerRadius: 4))
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        // Out of the keyboard's focus order while a pane is open (#145).
        .keyboardNavigable(!isKeypadCovered)
    }

    private func roundingOverlay() -> some View {
        MacRoundingPanel(
            palette: palette,
            isEnabled: viewModel.isResultRoundingEnabled,
            precision: viewModel.resultRoundingPrecision,
            maxPrecision: viewModel.maxResultRoundingPrecision,
            spokenValue: spokenDisplayValue,
            localizationBundle: currentLocalizationBundle,
            onSelectionChanged: { digits in
                if let digits {
                    viewModel.setResultRoundingPrecision(digits)
                } else {
                    viewModel.removeResultRounding()
                }
            },
            onDisableAndDismiss: {
                viewModel.removeResultRounding()
                closeRoundingOverlay()
            },
            onDismiss: { closeRoundingOverlay() }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func setActiveOverlay(_ overlay: OverlayPane?) {
        if activeOverlay == .rounding, overlay != .rounding {
            viewModel.commitResultRoundingInteraction()
        }
        // An open rate edit belongs to its panel; any overlay change abandons
        // it, including switching straight between VAT and Tip, which share
        // the editor.
        if overlay != activeOverlay {
            rateEditor.cancel()
        }

        if reduceMotionEnabled {
            activeOverlay = overlay
        } else {
            withAnimation(.easeInOut) {
                activeOverlay = overlay
            }
        }
        if overlay != .history {
            isResizingHistoryOverlay = false
            historyResizeHover = false
            historyTrashHover = false
            historyCloseHover = false
            storedHistoryOpen = showHistory
        }
    }

    private func resolvedHistoryOverlayHeight(defaultHeight: CGFloat, windowHeight: CGFloat) -> CGFloat {
        let maximumHeight = maximumHistoryOverlayHeight(windowHeight: windowHeight)
        let minimumHeight = minimumHistoryOverlayHeight(maximumHeight: maximumHeight)
        guard let historyOverlayHeight else {
            return defaultHistoryOverlayHeight(defaultHeight: defaultHeight, windowHeight: windowHeight)
        }

        return min(max(historyOverlayHeight, minimumHeight), maximumHeight)
    }

    private func defaultHistoryOverlayHeight(defaultHeight: CGFloat, windowHeight: CGFloat) -> CGFloat {
        let maximumHeight = maximumHistoryOverlayHeight(windowHeight: windowHeight)
        let minimumHeight = minimumHistoryOverlayHeight(maximumHeight: maximumHeight)
        return min(defaultHeight, min(maximumHeight, minimumHeight * 1.5))
    }

    private func minimumHistoryOverlayHeight(maximumHeight: CGFloat) -> CGFloat {
        min(maximumHeight, 208)
    }

    private func maximumHistoryOverlayHeight(windowHeight: CGFloat) -> CGFloat {
        max(0, windowHeight * 0.8)
    }

    private func roundedHistoryOverlayHeight(_ height: CGFloat) -> CGFloat {
        height.rounded(.toNearestOrAwayFromZero)
    }

    private func setHistoryOverlayVisible(_ visible: Bool) {
        storedHistoryOpen = visible
        setActiveOverlay(visible ? .history : nil)
    }

    private func setRoundingOverlayVisible(_ visible: Bool) {
        if visible {
            viewModel.beginResultRounding()
        } else {
            viewModel.commitResultRoundingInteraction()
        }
        setActiveOverlay(visible ? .rounding : nil)
    }

    private func toggleHistoryOverlay() {
        setHistoryOverlayVisible(!showHistoryOverlay)
    }

    private func closeHistoryOverlay() {
        setHistoryOverlayVisible(false)
    }

    private func clearHistoryAfterClosingOverlay() {
        didClearHistoryOverlay = false
        closeHistoryOverlay()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            viewModel.clearHistory()
        }
    }

    private func toggleRoundingOverlay() {
        setRoundingOverlayVisible(!showRoundingOverlay)
    }

    private func closeRoundingOverlay() {
        setRoundingOverlayVisible(false)
    }

    /// Down Arrow opens the rounding pane unless Settings has turned that
    /// shortcut off (#154). The menu command and the rounding function key
    /// still open it, so rounding stays reachable.
    private func openRoundingOverlayFromKeyboard() {
        guard !showRoundingOverlay, !windowSettings.disablesSwipeDownToRound else { return }
        setRoundingOverlayVisible(true)
    }

    private func stepTipRateFromKeyboard(up: Bool) {
        if let next = TipRateStep.next(after: tipRate, up: up) {
            tipRate = next
        }
    }

    private func adjustRoundingSelectionFromKeyboard(delta: Int) -> Bool {
        guard showRoundingOverlay else { return false }

        let currentStep = viewModel.isResultRoundingEnabled ? viewModel.resultRoundingPrecision : 0
        let maximumStep = viewModel.maxResultRoundingPrecision
        let nextStep = min(max(currentStep + delta, 0), maximumStep)

        guard nextStep != currentStep else { return true }

        if nextStep == 0 {
            viewModel.removeResultRounding()
        } else {
            viewModel.setResultRoundingPrecision(nextStep)
        }
        // The arrows change the slider without VoiceOver's focus being on it,
        // so say the rounded result (#145).
        VoiceOver.announce(spokenDisplayValue)

        return true
    }

    /// What the display shows, as VoiceOver should say it.
    private var spokenDisplayValue: String {
        let state = viewModel.displaySpeechState
        return state.isError
            ? state.display
            : DisplaySpeech.spokenDisplay(state, localize: speechLocalize)
    }

    /// Shift + Up/Down are the display-resize menu shortcuts. The local key
    /// monitor sees events before the menu does, so it has to leave these alone
    /// or it would consume them — Shift + Down otherwise opened the rounding
    /// overlay instead of resizing.
    private func isDisplayResizeShortcut(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.shift) else { return false }
        return event.keyCode == 125 || event.keyCode == 126
    }

    private func handleRoundingOverlayKey(_ event: NSEvent) -> Bool {
        guard showRoundingOverlay else { return false }
        if isDisplayResizeShortcut(event) { return false }

        switch event.keyCode {
        case 126, 36, 76:
            // Return closes the pane, as in VAT and Tip; Space presses the
            // focused control.
            closeRoundingOverlay()
            return true
        case 119:
            closeRoundingOverlay()
            return true
        case 125:
            // Already in the rounding overlay; no additional down-arrow action.
            return true
        case 53:
            // Escape closes, like the close button (#145).
            closeRoundingOverlay()
            return true
        case 51, 117:
            // Delete presses the trash: rounding off, and the pane closes.
            viewModel.removeResultRounding()
            closeRoundingOverlay()
            return true
        default:
            return false
        }
    }

    private func handleHistoryOverlayKey(_ event: NSEvent) -> Bool {
        guard showHistoryOverlay else { return false }

        switch event.keyCode {
        case 53, 119:
            closeHistoryOverlay()
            return true
        case 36, 76:
            // Return is =, so with nothing to evaluate here it does nothing;
            // Space reuses a focused row.
            return true
        case 51, 117:
            // Delete presses the trash: clears the history, or just closes
            // when there is none (#145).
            if viewModel.history.isEmpty {
                closeHistoryOverlay()
            } else {
                clearHistoryAfterClosingOverlay()
            }
            return true
        default:
            // Suppress calculator input while history overlay is active.
            return true
        }
    }

    private func toggleHistoryVisibility() {
        withAnimation {
            userToggledHistory = true
            logUI("History toggle tapped (before) showHistory=\(showHistory) keyWindow#\(NSApp.keyWindow?.windowNumber ?? -1)")
            if usesCompactHistoryOverlay {
                toggleHistoryOverlay()
            } else {
                handleHistoryToggle()
            }
            storeWindowSize()
            logUI("History toggle tapped (after) showHistory=\(showHistory) keyWindow#\(NSApp.keyWindow?.windowNumber ?? -1)")
        }
    }

    private func setSettingsOverlayVisible(_ visible: Bool) {
        setActiveOverlay(visible ? .settings : nil)
    }

    private func toggleSettingsOverlay() {
        setSettingsOverlayVisible(!showSettingsOverlay)
    }

    private func closeSettingsOverlay() {
        setSettingsOverlayVisible(false)
    }

    /// Closes whatever is in front: the function-key chooser, then any pane.
    private func closeTopPane() {
        if functionChooser != nil {
            dismissFunctionChooser()
        } else {
            closeActiveOverlay()
        }
        // Typing goes back to the calculator.
        returnFocusToCalculator()
    }

    private func closeActiveOverlay() {
        switch activeOverlay {
        case .history:
            closeHistoryOverlay()
        case .rounding:
            closeRoundingOverlay()
        case .settings:
            closeSettingsOverlay()
        case .vat, .tip, .unit:
            setActiveOverlay(nil)
        case nil:
            break
        }
    }

    /// Leaving currency mode takes its tools with it, so a panel is never left
    /// open over a calculator that is no longer in the mode.
    private func dismissCurrencyToolsIfNeeded() {
        if activeOverlay == .unit, !viewModel.isMeasurementMode {
            setActiveOverlay(nil)
            return
        }
        guard viewModel.activeCurrencySymbol == nil else { return }
        guard activeOverlay == .vat || activeOverlay == .tip else { return }
        setActiveOverlay(nil)
    }

    // Routes a hardware-keyboard event to a calculator action. Returns true when
    // handled so the event is consumed. Active overlays get first refusal.
    @discardableResult
    /// Handles a key and, when VoiceOver is on, says which key it was:
    /// typing never moves VoiceOver's focus to the on-screen keys, so without
    /// this nothing is heard until Enter (#145).
    private func handleKeyAndSpeak(_ event: NSEvent) -> Bool {
        // Tab and Shift-Tab always go to the window, which moves keyboard
        // focus between controls, in a pane or on the calculator (#145).
        if event.keyCode == 48 {
            isTabNavigating = true
            // From the calculator's key catcher, which sits outside SwiftUI's
            // controls, Tab is handed to the window's key-view loop, which
            // leads into them (#164). Between controls SwiftUI moves it.
            if let window = windowReference, window.firstResponder is KeyCatcherView {
                window.autorecalculatesKeyViewLoop = true
                if event.modifierFlags.contains(.shift) {
                    window.selectPreviousKeyView(nil)
                } else {
                    window.selectNextKeyView(nil)
                }
                DebugLog.emit("FOCUS", "tab moved focus from the catcher to \(String(describing: window.firstResponder))")
                return true
            }
            return false
        }

        // With a pane open, Space presses whichever of its controls has
        // keyboard focus. The pane's own keys (the arrows and Return in
        // Rounding, Escape everywhere) carry on as before.
        let isPaneOpen = activeOverlay != nil || functionChooser != nil
        if isPaneOpen, event.keyCode == 49 {
            return false
        }

        // A control Tab has moved to, or a history row, takes Space, which
        // presses it (#164). Return is always =, never a button.
        if MacHistoryRowFocus.isFocused(in: windowReference) || isControlFocused,
           event.keyCode == 49,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            return false
        }

        // Settings is a pane of ordinary controls: Escape closes it, and no
        // key reaches the calculator behind it.
        if activeOverlay == .settings {
            if event.keyCode == 53 {
                closeSettingsOverlay()
                return true
            }
            return false
        }

        let word = spokenWord(for: event)
        let handled = handleKey(event)
        if handled {
            speakKeyPress(word)
            // Typing, or a key that closed the pane (Escape, Delete), hands
            // keyboard focus back to the calculator: the focus ring leaves the
            // control Tab had moved to, and Return is = again (#164).
            // A key used inside an open pane (the arrows) leaves focus there.
            if isTabNavigating, activeOverlay == nil, functionChooser == nil {
                returnFocusToCalculator()
            }
        }
        return handled
    }

    /// Hands keyboard focus back to the calculator's key catcher.
    private func returnFocusToCalculator() {
        isTabNavigating = false
        if let window = windowReference,
           let catcher = window.contentView?.firstDescendant(ofType: KeyCatcherView.self) {
            window.makeFirstResponder(catcher)
        }
    }

    /// Keyboard focus is on one of the window's controls, put there by Tab,
    /// rather than on the calculator's own key catcher.
    private var isControlFocused: Bool {
        guard isTabNavigating,
              let window = windowReference,
              let responder = window.firstResponder as? NSView else { return false }
        return !(responder is KeyCatcherView)
    }

    private func spokenWord(for event: NSEvent) -> String? {
        guard NSWorkspace.shared.isVoiceOverEnabled,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            return nil
        }
        if event.keyCode == 51 || event.keyCode == 117 { // Backspace / Delete
            return speechLocalize("a11y.key.delete")
        }
        guard let characters = event.charactersIgnoringModifiers, characters.count == 1 else {
            return nil
        }
        return DisplaySpeech.spokenKey(characters, localize: speechLocalize)
    }

    /// Says a key's word. It interrupts the previous key's word, so fast
    /// typing never leaves VoiceOver lagging behind.
    private func speakKeyPress(_ word: String?) {
        guard let word, !word.isEmpty else { return }
        announceForVoiceOver(word)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        // While a VAT or Tip rate is being typed, every key belongs to its text
        // field rather than to the calculator (#124).
        if rateEditor.isEditing {
            return false
        }

        let hasNoModifiers = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty

        // In the Tip pane, ← and → move the rate slider a notch, like they
        // move the rounding slider; the pane says the new amounts.
        if activeOverlay == .tip, event.keyCode == 123 || event.keyCode == 124, hasNoModifiers {
            stepTipRateFromKeyboard(up: event.keyCode == 124)
            return true
        }

        // Delete presses the UNIT pane's trash: every setting back to its
        // default, with the pane left open to show it.
        if activeOverlay == .unit, event.keyCode == 51 || event.keyCode == 117, hasNoModifiers {
            applyMeasurementSettings(.defaults(for: viewModel.numberFormatStyle))
            return true
        }

        // Delete presses the pane's trash: VAT or Tip comes off the display
        // and the pane closes (#145).
        if activeOverlay == .vat || activeOverlay == .tip,
           event.keyCode == 51 || event.keyCode == 117, hasNoModifiers {
            viewModel.removeLiveToolResult(activeOverlay == .vat ? .vat : .tip)
            setActiveOverlay(nil)
            return true
        }

        // VAT and Tip apply live to the display, so any other key on the
        // calculator while one is open — typing, or a shortcut such as ⌘V, ⌘Z
        // or ⌘Delete — closes it first: the result stays, and the key then
        // does what it always does. Escape just closes the pane.
        if activeOverlay == .vat || activeOverlay == .tip {
            closeToolPane()
            if event.keyCode == 53 { return true }
        }

        // While the action chooser is open, Escape closes it, leaving the key
        // as it was; every other key belongs to the chooser (Tab to move
        // between its buttons, Space to press one) and not to the calculator
        // (#131).
        if let session = functionChooser {
            // The reset confirmation takes its own keys.
            if session.isConfirmingReset { return false }
            switch event.keyCode {
            // Delete presses the trash, which asks before resetting (#145).
            case 51, 117:
                functionChooser?.isConfirmingReset = true
                return true
            case 53:
                dismissFunctionChooser()
                return true
            // The arrows move the highlight through the options and Return
            // gives the key the highlighted one (#145).
            case 123: moveFunctionChooserHighlight(by: -1); return true
            case 124: moveFunctionChooserHighlight(by: 1); return true
            case 126: moveFunctionChooserHighlight(by: -CalculatorFunctionKeyChooser.columns); return true
            case 125: moveFunctionChooserHighlight(by: CalculatorFunctionKeyChooser.columns); return true
            case 36, 76:
                if let function = functionChooser?.highlighted {
                    commitFunctionChooser(function)
                }
                return true
            default:
                return false
            }
        }

        let chars = event.charactersIgnoringModifiers ?? ""
        let inputChars = event.characters ?? chars
        let insertFunctionCharacter = Character(UnicodeScalar(NSInsertFunctionKey)!)
        let isInsertKey = event.keyCode == 114
            || chars.contains(insertFunctionCharacter)
            || inputChars.contains(insertFunctionCharacter)
        DebugLog.emit(
            "KEY",
            "macOS key route keyCode:\(event.keyCode) modifiers:\(event.modifierFlags.rawValue) chars:\(debugKeyCharacters(event.charactersIgnoringModifiers)) input:\(debugKeyCharacters(event.characters)) insert:\(isInsertKey) overlay:\(String(describing: activeOverlay)) canEdit:\(viewModel.canDirectlyEditDisplay)"
        )
        var handled = false
        let isCommand = event.modifierFlags.contains(.command)

        if isCommand {
            if event.keyCode == 51 || event.keyCode == 117 { // Cmd + Backspace/Delete = clear all
                viewModel.clearAll()
                return true
            }
            switch chars.lowercased() {
            case ",":
                // ⌘, opens Settings, as in every Mac app (#164).
                toggleSettingsOverlay()
                return true
            case "c":
                // The monitor sees events before the menus do, so the Copy
                // Operation menu item's ⇧⌘C would never reach it — the same
                // trap that swallowed the display-resize shortcuts in #110.
                if event.modifierFlags.contains(.shift) {
                    copyCurrentOperationToPasteboard()
                } else {
                    copyCurrentResultToPasteboard()
                }
                return true
            case "v":
                viewModel.pasteFromPasteboard()
                return true
            case "z":
                if event.modifierFlags.contains(.shift) {
                    viewModel.redo()
                } else {
                    viewModel.undo()
                }
                return true
            case "y":
                viewModel.redo()
                return true
            default:
                return false
            }
        }

        if handleHistoryOverlayKey(event) {
            return true
        }

        if handleRoundingOverlayKey(event) {
            return true
        }

        if activeOverlay == nil, isInsertKey {
            guard viewModel.canDirectlyEditDisplay else {
                DebugLog.emit("KEY", "macOS insert detected but direct display editing is unavailable")
                return true
            }
            let trailingBoundary = Array(viewModel.display).count
            viewModel.setDisplayEditCursor(displayBoundaryIndex: trailingBoundary)
            DebugLog.emit("KEY", "macOS insert enabled display editing at boundary:\(trailingBoundary)")
            return true
        }

        if isInsertKey {
            DebugLog.emit("KEY", "macOS insert detected but blocked by active overlay:\(String(describing: activeOverlay))")
        }

        if isDisplayResizeShortcut(event) { return false }

        // Keypad support by keyCode
        switch event.keyCode {
        case 123:
            if !showRoundingOverlay {
                return viewModel.moveDisplayEditCursorLeft()
            }
            return adjustRoundingSelectionFromKeyboard(delta: -1)
        case 124:
            if !showRoundingOverlay {
                return viewModel.moveDisplayEditCursorRight()
            }
            return adjustRoundingSelectionFromKeyboard(delta: 1)
        case 125:
            openRoundingOverlayFromKeyboard()
            return true
        case 82: viewModel.inputDigit("0"); return true
        case 83: viewModel.inputDigit("1"); return true
        case 84: viewModel.inputDigit("2"); return true
        case 85: viewModel.inputDigit("3"); return true
        case 86: viewModel.inputDigit("4"); return true
        case 87: viewModel.inputDigit("5"); return true
        case 88: viewModel.inputDigit("6"); return true
        case 89: viewModel.inputDigit("7"); return true
        case 91: viewModel.inputDigit("8"); return true
        case 92: viewModel.inputDigit("9"); return true
        case 65: viewModel.inputDecimal(); return true // keypad .
        case 67: viewModel.setOperator(.multiply); return true
        case 69: viewModel.setOperator(.add); return true
        case 75: viewModel.setOperator(.divide); return true
        case 78: viewModel.setOperator(.subtract); return true
        case 81, 76:
            playEnterButtonSoundIfEnabled()
            viewModel.evaluate()
            return true // keypad = / enter
        default:
            break
        }

        if event.keyCode == 53 { // Escape
            if viewModel.isDirectlyEditingDisplay {
                viewModel.clearDisplayEditCursor()
                return true
            }
            viewModel.clearAll()
            return true
        }
        if event.keyCode == 119 { // End
            if viewModel.isDirectlyEditingDisplay {
                viewModel.clearDisplayEditCursor()
                return true
            }
            viewModel.clearAll()
            return true
        }
        if event.keyCode == 51 || event.keyCode == 117 { // Backspace/Delete
            viewModel.backspace()
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 || chars == "=" { // Return / Enter / =
            if (event.keyCode == 36 || event.keyCode == 76), viewModel.isDirectlyEditingDisplay {
                viewModel.clearDisplayEditCursor()
                return true
            }
            playEnterButtonSoundIfEnabled()
            viewModel.evaluate()
            return true
        }

        // Measure mode's own keys come first: `'`, `"`, unit letters, and `/`
        // inside a number (#139).
        if viewModel.handleMeasurementKey(inputChars) {
            return true
        }

        switch inputChars {
        case "(":
            viewModel.inputParenthesis("(")
            handled = true
        case ")":
            viewModel.inputParenthesis(")")
            handled = true
        case "0","1","2","3","4","5","6","7","8","9":
            viewModel.inputDigit(inputChars)
            handled = true
        case "+": viewModel.setOperator(.add)
            handled = true
        case "-": viewModel.setOperator(.subtract)
            handled = true
        case "*", "x", "X": viewModel.setOperator(.multiply)
            handled = true
        case "/": viewModel.setOperator(.divide)
            handled = true
        case ".": viewModel.inputDecimal()
            handled = true
        case "%": viewModel.applyPercent()
            handled = true
        case "$", "€", "£", "¥", "₹", "₩", "₽", "฿", "₺", "₫", "₴", "₪", "₦", "₱", "₲", "₡", "₵", "₭", "₮", "₤", "₳", "₸", "₼", "₾", "₣", "₠", "₧", "₯", "₿":
            viewModel.inputTypedCurrencySymbol(inputChars)
            handled = true
        default:
            break
        }

        return handled
    }

    private func playEnterButtonSoundIfEnabled() {
        guard !windowSettings.disablesButtonSound else {
            return
        }

        CalculatorButtonSound.playEnterClick()
    }

    // MARK: - Button metadata

    private struct ButtonItem {
        let title: String
        let kind: CalculatorButton.Kind
        let action: () -> Void
        let enabled: Bool
        let columnSpan: Int
        /// Drawn instead of `title` when the assigned function is an SF Symbol.
        let symbolName: String?
        /// Set when the user can reassign this key by pressing and holding it.
        let slot: CalculatorFunctionSlot?
        /// Overrides the title as the VoiceOver label, so a reassigned key
        /// announces the function's name rather than its glyph.
        let accessibilityLabel: String?

        init(
            title: String,
            kind: CalculatorButton.Kind,
            action: @escaping () -> Void,
            enabled: Bool,
            columnSpan: Int = 1,
            symbolName: String? = nil,
            slot: CalculatorFunctionSlot? = nil,
            accessibilityLabel: String? = nil
        ) {
            self.title = title
            self.kind = kind
            self.action = action
            self.enabled = enabled
            self.columnSpan = columnSpan
            self.symbolName = symbolName
            self.slot = slot
            self.accessibilityLabel = accessibilityLabel
        }
    }

    private struct CompactActionItem {
        let slot: CalculatorFunctionSlot
        let function: CalculatorFunctionKey
        let accessibilityLabel: String
        let isBare: Bool
        let action: (() -> Void)?
    }

    // The keypad below the action row: clear, two configurable keys, digits,
    // operators and the equals key.
    private func basicKeypadButtons() -> [ButtonItem] {
        let errorMode = viewModel.isErrorState
        func isEnabled(title: String, kind: CalculatorButton.Kind) -> Bool {
            guard errorMode else { return true }
            let allowedTitles: Set<String> = ["C", "AC", "( )", ".", "0","1","2","3","4","5","6","7","8","9"]
            if allowedTitles.contains(title) { return true }
            return kind == .number
        }

        let clearButtonTitle = viewModel.shouldShowAllClearButton ? "AC" : "C"

        return [
            ButtonItem(title: clearButtonTitle, kind: .function, action: { self.handleContextualClear() }, enabled: isEnabled(title: clearButtonTitle, kind: .function)),
            configurableKeypadButton(for: .parenthesesKey, errorMode: errorMode),
            configurableKeypadButton(for: .percentKey, errorMode: errorMode),
            ButtonItem(title: "÷", kind: .operation, action: { viewModel.setOperator(.divide) }, enabled: isEnabled(title: "÷", kind: .operation)),
            ButtonItem(title: "7", kind: .number, action: { viewModel.inputDigit("7") }, enabled: isEnabled(title: "7", kind: .number)),
            ButtonItem(title: "8", kind: .number, action: { viewModel.inputDigit("8") }, enabled: isEnabled(title: "8", kind: .number)),
            ButtonItem(title: "9", kind: .number, action: { viewModel.inputDigit("9") }, enabled: isEnabled(title: "9", kind: .number)),
            ButtonItem(title: "×", kind: .operation, action: { viewModel.setOperator(.multiply) }, enabled: isEnabled(title: "×", kind: .operation)),
            ButtonItem(title: "4", kind: .number, action: { viewModel.inputDigit("4") }, enabled: isEnabled(title: "4", kind: .number)),
            ButtonItem(title: "5", kind: .number, action: { viewModel.inputDigit("5") }, enabled: isEnabled(title: "5", kind: .number)),
            ButtonItem(title: "6", kind: .number, action: { viewModel.inputDigit("6") }, enabled: isEnabled(title: "6", kind: .number)),
            ButtonItem(title: "−", kind: .operation, action: { viewModel.setOperator(.subtract) }, enabled: isEnabled(title: "−", kind: .operation)),
            ButtonItem(title: "1", kind: .number, action: { viewModel.inputDigit("1") }, enabled: isEnabled(title: "1", kind: .number)),
            ButtonItem(title: "2", kind: .number, action: { viewModel.inputDigit("2") }, enabled: isEnabled(title: "2", kind: .number)),
            ButtonItem(title: "3", kind: .number, action: { viewModel.inputDigit("3") }, enabled: isEnabled(title: "3", kind: .number)),
            ButtonItem(title: "+", kind: .operation, action: { viewModel.setOperator(.add) }, enabled: isEnabled(title: "+", kind: .operation)),
            ButtonItem(title: ".", kind: .number, action: { viewModel.inputDecimal() }, enabled: isEnabled(title: ".", kind: .number)),
            ButtonItem(title: "0", kind: .number, action: { viewModel.inputDigit("0") }, enabled: isEnabled(title: "0", kind: .number)),
            ButtonItem(
                title: equalsButtonTitle,
                kind: .accent,
                action: { viewModel.evaluate() },
                enabled: isEnabled(title: equalsButtonTitle, kind: .accent),
                columnSpan: 2
            )
        ]
    }

    // MARK: - Configurable function keys (#67)

    /// Which functions this window currently shows. Held per window, the same
    /// way every other window preference is: an open window keeps its own
    /// layout, and a new window starts from the most recently persisted one.
    var functionKeyAssignments: CalculatorFunctionKeyAssignments {
        windowSettings.functionKeyAssignments
    }

    func functionKeyLabel(_ function: CalculatorFunctionKey) -> String {
        macLocalized(function.accessibilityLabelKey, bundle: currentLocalizationBundle)
    }

    /// A mode's key is lit while its mode is on: the currency key in Currency
    /// mode, the tape measure in Measure mode (#139).
    func isModeKeyLit(_ function: CalculatorFunctionKey) -> Bool {
        switch function {
        case .currency: return viewModel.activeCurrencySymbol != nil
        case .measurement: return viewModel.isMeasurementMode
        default: return false
        }
    }

    func performFunction(_ function: CalculatorFunctionKey) {
        let speechBefore = viewModel.displaySpeechState
        switch function {
        case .undo: viewModel.undo()
        case .redo: viewModel.redo()
        case .toggleSign: viewModel.toggleSign()
        case .currency: viewModel.toggleCurrencySymbol(windowSettings.currencySymbol)
        case .rounding: toggleRoundingOverlay()
        case .backspace: viewModel.backspace()
        case .squareRoot: viewModel.squareRoot()
        case .square: viewModel.square()
        case .cube: viewModel.cube()
        case .cubeRoot: viewModel.cubeRoot()
        case .reciprocal: viewModel.reciprocal()
        case .parentheses: viewModel.inputParentheses()
        case .percent: viewModel.applyPercent()
        case .measurement:
            withAnimation(ModeControlsTransition.animation) {
                viewModel.toggleMeasurementMode()
            }
        case .unitMillimetre, .unitCentimetre, .unitMetre, .unitKilometre,
             .unitInch, .unitFoot, .unitYard, .unitMile:
            if let unit = function.lengthUnit {
                viewModel.inputMeasurementUnit(unit)
            }
        }

        // Rounding opens a pane; everything else changes the display without
        // a sound, so say what it shows now (#145). The display's own
        // announcement for this change is skipped so the two don't overlap.
        if function != .rounding, NSWorkspace.shared.isVoiceOverEnabled {
            // Only a change the display will report is skipped there; a
            // no-op (± on zero) leaves no marker to swallow a later one.
            if viewModel.displaySpeechState != speechBefore {
                actionAnnouncedAt = Date()
            }
            announceForVoiceOver(DisplaySpeech.actionAnnouncement(
                functionKeyLabel(function),
                state: viewModel.displaySpeechState,
                localize: speechLocalize
            ))
        }
    }

    private func compactActionRowButtons(slots: [CalculatorFunctionSlot] = CalculatorFunctionSlot.actionRowSlots) -> [CompactActionItem] {
        let assignments = functionKeyAssignments
        return slots.map { slot in
            let function = assignments[slot]
            return CompactActionItem(
                slot: slot,
                function: function,
                accessibilityLabel: functionKeyLabel(function),
                isBare: false,
                action: { performFunction(function) }
            )
        }
    }

    /// A large keypad key whose function the user chose.
    private func configurableKeypadButton(for slot: CalculatorFunctionSlot, errorMode: Bool) -> ButtonItem {
        let function = functionKeyAssignments[slot]
        var title: String
        var symbolName: String?

        switch function.presentation {
        case .symbol(let name):
            title = ""
            symbolName = name
        case .text(let glyph):
            title = glyph
            symbolName = nil
        case .currencySymbol:
            title = windowSettings.currencySymbol
            symbolName = nil
        case .asset(let name):
            title = ""
            symbolName = "asset:" + name
        }

        return ButtonItem(
            title: title,
            kind: .function,
            action: { performFunction(function) },
            enabled: !errorMode || function.isEnabledInErrorState,
            symbolName: symbolName,
            slot: slot,
            accessibilityLabel: functionKeyLabel(function)
        )
    }

    private func handleContextualClear() {
        viewModel.clearEntry()
    }

    // MARK: - Colors

    private var surfaceColor: Color { palette.surface }
    private var panelColor: Color { palette.panel }
    private var fadedForeground: Color { palette.textSecondary }

    private var primaryForeground: Color { palette.textPrimary }
    private var memoryOverlayBackgroundColor: Color {
        if colorScheme == .dark {
            return Color(red: 29.0 / 255.0, green: 29.0 / 255.0, blue: 29.0 / 255.0)
        }
        return Color(red: 241.0 / 255.0, green: 241.0 / 255.0, blue: 241.0 / 255.0)
    }

    private var memoryOverlayRowBackgroundColor: Color { palette.historyTileBackground }

    private var memoryOverlayRowHoverColor: Color {
        palette.historyTileBackground
    }

    private var overlayScrimOpacity: Double { 0.35 }
}

private struct MemoryControlsBoundsKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

private struct CompactActionButton: View {
    let slot: CalculatorFunctionSlot
    let function: CalculatorFunctionKey
    let currencySymbol: String
    let accessibilityLabel: String
    let changeActionName: String
    let editActionName: String
    let holdHint: String
    let isBare: Bool
    let height: CGFloat
    let disabled: Bool
    let isConfigurable: Bool
    let palette: Palette
    let action: () -> Void
    let onChooserOpen: (CalculatorFunctionSlot, CGRect, Bool) -> Void
    /// Shown in the accent colour while the mode it toggles is on: the
    /// currency key in Currency mode, since All Clear does not leave it.
    var isHighlighted: Bool = false
    @ScaledMetric(relativeTo: .title2) private var controlDynamicTypeScale: CGFloat = 1.0
        @AppStorage(TextSizePreference.storageKey) private var storedTextSize = TextSizePreference.system.rawValue
    @State private var hovering: Bool = false
    @State private var globalFrame: CGRect = .zero

    private var cornerRadius: CGFloat { min(max(height * 0.28, 5), 10) }

    /// The folded-down corner marking a key whose function can be changed.
    private var ear: CGFloat {
        isConfigurable && !isBare ? FunctionKeyEar.size(forKeyHeight: height, isActionRow: true) : 0
    }

    private var keyShape: FunctionKeyShape {
        FunctionKeyShape(cornerRadius: cornerRadius, ear: ear)
    }

    var body: some View {
        Group {
            if disabled {
                Color.clear
            } else {
                Button(action: action) {
                    FunctionKeyGlyph(
                        function: function,
                        currencySymbol: currencySymbol,
                        fontSize: boundedIconFontSize,
                        color: labelColor
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(keyShape)
                }
                .buttonStyle(KeyboardPlainButtonStyle())
                .accessibilityLabel(Text(accessibilityLabel))
                .accessibilityHint(isConfigurable ? Text(holdHint) : Text(""))
                .accessibilityActions {
                    // Only a configurable key offers the action, so VoiceOver
                    // never lists one that would do nothing.
                    if isConfigurable {
                        Button(changeActionName) { onChooserOpen(slot, globalFrame, false) }
                    }
                }
                .background(
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear { globalFrame = proxy.frame(in: .global) }
                            .onChange(of: proxy.frame(in: .global)) { _, updated in globalFrame = updated }
                    }
                )
                .functionKeyContextMenu(slot: isConfigurable ? slot : nil, editLabel: editActionName) { slot in
                    onChooserOpen(slot, globalFrame, false)
                }
                .background(background)
                .clipShape(keyShape)
                .functionKeyEar(cornerRadius: cornerRadius, ear: ear, color: isHighlighted ? palette.accentText.opacity(0.3) : palette.functionKeyEar)
                .overlay(
                    keyShape
                        .fill(palette.buttonHoverOverlay)
                        .opacity(hovering ? 1.0 : 0.0)
                        .allowsHitTesting(false)
                )
                .onHover { hovering in
                    self.hovering = hovering
                    if hovering { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
                }
            }
        }
        .frame(height: height)
    }

    private var boundedIconFontSize: CGFloat {
        let effectiveControlScale = max(
            controlDynamicTypeScale,
            macTextScale(storedTextSize, for: .title2, baseline: 22)
        )
        let baseSize = min(max(height * 0.52, 11), 17)
        let maxSize = max(baseSize, height * 0.82)
        return min(max(baseSize, baseSize * effectiveControlScale), maxSize)
    }

    @ViewBuilder
    private var background: some View {
        if isBare {
            Color.clear
        } else {
            keyShape
                .fill(fill)
        }
    }

    private var fill: AnyShapeStyle {
        isHighlighted ? AnyShapeStyle(palette.accentGradient) : AnyShapeStyle(palette.buttonOperation)
    }

    private var labelColor: Color {
        isHighlighted ? palette.accentText : palette.textPrimary
    }
}

// MARK: - Button view

    private struct CalculatorButton: View {
        enum Kind {
            case number
            case function
            case operation
            case accent
        }

        let title: String
        let kind: Kind
        let height: CGFloat
        let disablesButtonSound: Bool
        let action: () -> Void
        let enabled: Bool
        let palette: Palette
        var symbolName: String? = nil
        var accessibilityLabelOverride: String? = nil
        var slot: CalculatorFunctionSlot? = nil
        var changeActionName: String = ""
        var editActionName: String = ""
        var holdHint: String = ""
        var onChooserOpen: ((CalculatorFunctionSlot, CGRect, Bool) -> Void)? = nil
        var operatorRevealProgress: Double = 0.0
        var operatorAnimFadeOpacity: Double = 1.0
        var reduceMotionEnabled: Bool = false
        /// Accent fill while the mode this key toggles is on (the currency key
        /// in Currency mode).
        var isHighlighted: Bool = false
        @ScaledMetric(relativeTo: .title2) private var controlDynamicTypeScale: CGFloat = 1.0
        @AppStorage(TextSizePreference.storageKey) private var storedTextSize = TextSizePreference.system.rawValue

        @State private var hovering: Bool = false
        @State private var globalFrame: CGRect = .zero
        @State private var shimmerProgress: CGFloat = 0
        @State private var shimmerVisible: Bool = false
        @State private var pressPopScale: CGFloat = 1.0
        @State private var pointerIsDown: Bool = false
        @State private var pressPopGeneration: Int = 0
        private static let popGrowDuration: TimeInterval = 0.05
        private static let popSpringResponse: Double = 0.18
        private static let popSpringDamping: Double = 0.62
        @Environment(\.colorScheme) private var colorScheme

        var body: some View {
            Button(action: handleTap) {
                labelView
                    .scaleEffect(x: horizontalScale, y: 1.0, anchor: .center)
                    .scaleEffect(pressPopScale)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(keyShape)
            }
            .buttonStyle(KeyboardPlainButtonStyle())
            .accessibilityLabel(Text(accessibilityLabelOverride ?? title))
            .accessibilityHint(slot == nil ? Text("") : Text(holdHint))
            .accessibilityActions {
                if let slot {
                    Button(changeActionName) { onChooserOpen?(slot, globalFrame, false) }
                }
            }
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { globalFrame = proxy.frame(in: .global) }
                        .onChange(of: proxy.frame(in: .global)) { _, updated in globalFrame = updated }
                }
            )
            .functionKeyContextMenu(slot: slot, editLabel: editActionName) { slot in
                onChooserOpen?(slot, globalFrame, false)
            }
            .background(buttonBackground)
            .foregroundStyle(foregroundColor)
            .opacity(enabled ? 1.0 : 0.35)
            .frame(height: max(height, 1))
            .clipShape(keyShape)
            .overlay(
                keyShape
                    .stroke(borderColor, lineWidth: 1)
            )
            .functionKeyEar(cornerRadius: 6, ear: ear, color: isHighlighted ? palette.accentText.opacity(0.3) : palette.functionKeyEar)
            .overlay(
                keyShape
                    .fill(hoverOverlay)
                    .opacity(hovering ? 1.0 : 0.0)
                    .allowsHitTesting(false)
            )
            .overlay {
                if kind == .accent && shimmerVisible {
                    GeometryReader { geo in
                        let diagonal = (geo.size.width * geo.size.width + geo.size.height * geo.size.height).squareRoot()
                        let travel = diagonal * 3.0
                        let offset = (0.5 - shimmerProgress) * travel

                        keyShape
                            .fill(Color.white.opacity(0.08))
                            .overlay {
                                Rectangle()
                                    .fill(
                                        LinearGradient(
                                            colors: [
                                                Color.white.opacity(0),
                                                Color.white.opacity(0.58),
                                                Color.white.opacity(0)
                                            ],
                                            startPoint: .bottomTrailing,
                                            endPoint: .topLeading
                                        )
                                    )
                                            .frame(width: max(diagonal * 2.2, 60), height: diagonal * 3.2)
                                    .rotationEffect(.degrees(-36))
                                    .offset(x: offset, y: offset)
                            }
                    }
                    .clipShape(keyShape)
                    .allowsHitTesting(false)
                }
            }
            .contentShape(keyShape)
            .zIndex(pressPopScale > 1.001 ? 1 : 0)
            .disabled(!enabled)
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !pointerIsDown else { return }
                        pointerIsDown = true
                        triggerPressPopAnimation()
                    }
                    .onEnded { _ in
                        pointerIsDown = false
                    }
            )
            .onHover { hovering in
                self.hovering = hovering
                if hovering { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
            }
        }

        private func handleTap() {
            MacButtonSoundFeedback.playIfNeeded(disabled: disablesButtonSound, isEnterKey: kind == .accent)
            action()
            guard kind == .accent, !reduceMotionEnabled else { return }
            shimmerProgress = 0
            shimmerVisible = true
            withAnimation(.linear(duration: 0.17)) {
                shimmerProgress = 1
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                shimmerVisible = false
            }
        }

        private func triggerPressPopAnimation() {
            guard !reduceMotionEnabled else { return }
            pressPopGeneration += 1
            let currentGeneration = pressPopGeneration

            withAnimation(.easeOut(duration: Self.popGrowDuration)) {
                pressPopScale = 1.15
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + Self.popGrowDuration) {
                guard currentGeneration == pressPopGeneration else { return }
                withAnimation(.spring(response: Self.popSpringResponse, dampingFraction: Self.popSpringDamping)) {
                    pressPopScale = 1.0
                }
            }
        }

        private var backgroundColor: Color {
            switch kind {
            case .accent:
                return palette.accent
            case .operation, .function:
                return palette.buttonOperation
            case .number:
                return palette.buttonNumber
            }
        }

        private var borderColor: Color {
            palette.buttonBorder
        }

        private var horizontalScale: CGFloat {
            kind == .accent ? 1.2 : 1.0
        }

        private var foregroundColor: Color {
            if isHighlighted { return palette.accentText }
            switch kind {
            case .accent:
                return palette.accentText
            default:
                return palette.textPrimary
            }
        }

        private static let operatorRevealOrder: [String: Int] = ["+": 0, "−": 1, "×": 2, "÷": 3]

        private var backgroundStyle: AnyShapeStyle {
            AnyShapeStyle(backgroundColor)
        }

        @ViewBuilder
        private var buttonBackground: some View {
            if kind == .accent {
                keyShape
                    .fill(palette.accentGradient)
            } else if let revealOrder = Self.operatorRevealOrder[title],
               let gradColor = palette.operatorColumnColor(for: title) {
                let overlayOpacity = min(1.0, max(0.0, operatorRevealProgress - Double(revealOrder))) * operatorAnimFadeOpacity
                ZStack {
                    keyShape
                        .fill(backgroundColor)
                    keyShape
                        .fill(gradColor)
                        .opacity(overlayOpacity)
                }
            } else {
                keyShape
                    .fill(isHighlighted ? AnyShapeStyle(palette.accentGradient) : backgroundStyle)
            }
        }

        /// The folded-down corner marking a key whose function can be changed.
        private var ear: CGFloat {
            slot == nil ? 0 : FunctionKeyEar.size(forKeyHeight: height, isActionRow: false)
        }

        private var keyShape: FunctionKeyShape {
            FunctionKeyShape(cornerRadius: 6, ear: ear)
        }

        private var hoverOverlay: Color {
            palette.buttonHoverOverlay
        }

        private var primaryFontSize: CGFloat {
            let effectiveControlScale = max(
                controlDynamicTypeScale,
                macTextScale(storedTextSize, for: .title2, baseline: 22)
            )
            let baseSize = min(max(height * 0.38, 14), 28)
            let maxSize = max(baseSize, height * 0.82)
            return min(max(baseSize, baseSize * effectiveControlScale), maxSize)
        }

        private var boundedIconSquareSize: CGFloat {
            min(max(primaryFontSize * 1.35, 22), height * 0.9)
        }

        private var enterKeyTextFontSize: CGFloat {
            let normalizedProgress = min(max((primaryFontSize - 14) / 14, 0), 1)
            return 10 + normalizedProgress * 18
        }

        private var isEnterKeyTextButton: Bool {
            kind == .accent && title != "="
        }

        // A key whose assigned function is an SF Symbol draws the symbol; every
        // other key keeps the glyph rendering it has always had.
        @ViewBuilder
        private var labelView: some View {
            if let symbolName, symbolName.hasPrefix("asset:") {
                // A drawn icon from the symbol catalog: the tape measure (#139).
                Image(String(symbolName.dropFirst("asset:".count)), bundle: .enterCalcCore)
                    .resizable()
                    .renderingMode(.template)
                    .scaledToFit()
                    .frame(width: primaryFontSize * 1.1, height: primaryFontSize * 1.1)
            } else if let symbolName {
                Image(systemName: symbolName)
                    .font(EnterCalcFont.thinAppFont(size: primaryFontSize))
            } else if title == "1/x" {
                let iconWidth = boundedIconSquareSize
                let iconHeight = boundedIconSquareSize
                let iconFrameWidth = iconWidth
                let iconFrameHeight = iconHeight
                let iconScaleX: CGFloat = 0.94
                let iconScaleY: CGFloat = 0.94
                let iconOffsetX: CGFloat = 0
                let iconOffsetY: CGFloat = -0.1

                Image("one-over-x", bundle: .enterCalcCore)
                    .renderingMode(.template)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: iconWidth, height: iconHeight)
                    .frame(width: iconFrameWidth, height: iconFrameHeight)
                    .scaleEffect(x: iconScaleX, y: iconScaleY)
                    .offset(x: iconOffsetX, y: iconOffsetY)
            } else if title == "x²" {
                let iconWidth = boundedIconSquareSize
                let iconHeight = boundedIconSquareSize
                let iconFrameWidth = iconWidth
                let iconFrameHeight = iconHeight
                let iconScaleX: CGFloat = 0.9
                let iconScaleY: CGFloat = 0.9
                let iconOffsetX: CGFloat = 0
                let iconOffsetY: CGFloat = -0.15

                Image("x-squared", bundle: .enterCalcCore)
                    .renderingMode(.template)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: iconWidth, height: iconHeight)
                    .frame(width: iconFrameWidth, height: iconFrameHeight)
                    .scaleEffect(x: iconScaleX, y: iconScaleY)
                    .offset(x: iconOffsetX, y: iconOffsetY)
            } else if title == "√x" {
                let iconWidth = boundedIconSquareSize
                let iconHeight = boundedIconSquareSize
                let iconFrameWidth = iconWidth
                let iconFrameHeight = iconHeight
                let iconScaleX: CGFloat = 0.92
                let iconScaleY: CGFloat = 0.92
                let iconOffsetX: CGFloat = 0.15
                let iconOffsetY: CGFloat = -0.05

                Image("square-root", bundle: .enterCalcCore)
                    .renderingMode(.template)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: iconWidth, height: iconHeight)
                    .frame(width: iconFrameWidth, height: iconFrameHeight)
                    .scaleEffect(x: iconScaleX, y: iconScaleY)
                    .offset(x: iconOffsetX, y: iconOffsetY)
            } else {
                baseLabel
            }
        }

        private var baseLabel: some View {
            Text(title)
                .font(EnterCalcFont.thinAppFont(size: isEnterKeyTextButton ? enterKeyTextFontSize : primaryFontSize))
                .minimumScaleFactor(0.7)
                .lineLimit(1)
        }
    }

// MARK: - History UI

// Scrollable list of past calculations shown in the history overlay. Tapping a
// row reuses that entry; the trash button clears all history.
private struct HistoryPanel: View {
    let entries: [HistoryEntry]
    let onSelect: (HistoryEntry) -> Void
    let onClear: () -> Void
    let onCopyOperation: (HistoryEntry) -> Void
    let palette: Palette
    let textScale: CGFloat
    /// The operation line as drawn: repeating results marked (`33.3̅…`).
    let presentLine: (HistoryEntry, String) -> String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.macLocalizationBundle) private var localizationBundle
    @State private var hoverState: Bool = false
    @State private var didClearHistoryInPanel: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(macLocalized("history.title", bundle: localizationBundle))
                    .font(EnterCalcFont.appFont(size: 17 * textScale))
                    .foregroundStyle(primaryForeground)
                Spacer()
                if !entries.isEmpty {
                    Button {
                        DebugLog.emit("UI", "History clear tapped")
                        didClearHistoryInPanel = true
                        onClear()
                    } label: {
                        Image(systemName: "trash")
                            .frame(width: 16, height: 16, alignment: .center)
                            .padding(6)
                            .background(hoverState ? hoverBackground : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    .buttonStyle(KeyboardPlainButtonStyle(cornerRadius: 7, borderless: true))
                    .foregroundStyle(primaryForeground)
                    .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .onHover { hovering in
                        hoverState = hovering
                        hovering ? NSCursor.pointingHand.set() : NSCursor.arrow.set()
                    }
                    .help(macLocalized("history.clear", bundle: localizationBundle))
                    .accessibilityLabel(Text(macLocalized("history.clear", bundle: localizationBundle)))
                }
            }

            if entries.isEmpty {
                let emptyHistoryMessage = macLocalized(didClearHistoryInPanel ? "history.emptyAfterClear" : "history.empty", bundle: localizationBundle)
                if emptyHistoryMessage.isEmpty {
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text(emptyHistoryMessage)
                        .font(EnterCalcFont.appFont(size: 15 * textScale))
                        .foregroundStyle(fadedForeground)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: didClearHistoryInPanel ? .top : .center)
                        .padding(.top, didClearHistoryInPanel ? 6 : 0)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(entries) { entry in
                            HistoryEntryRow(
                                entry: entry,
                                primaryForeground: primaryForeground,
                                fadedForeground: fadedForeground,
                                tileBackground: historyTileBackground,
                                textScale: textScale,
                                onSelect: { onSelect(entry) },
                                onCopyOperation: {
                                    onCopyOperation(entry)
                                },
                                presentLine: presentLine
                            )
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 12)
                }
            }
        }
        .onChange(of: entries.count) { _, count in
            if count > 0 {
                didClearHistoryInPanel = false
            }
        }
        .padding(6)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(historyBackground)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private var primaryForeground: Color { palette.textPrimary }

    private var fadedForeground: Color { palette.textSecondary }

    private var historyBackground: Color { palette.historyBackground }

    private var historyTileBackground: Color { palette.historyTileBackground }

    private var hoverBackground: Color { palette.headerHover }
}

// A single history row: the operation on top, the result below. Right-click
// offers "Copy Operation".
private struct HistoryEntryRow: View {
    @FocusState private var isKeyboardFocused: Bool
    @Environment(\.keyboardNavigable) private var isKeyboardNavigable
    let entry: HistoryEntry
    let primaryForeground: Color
    let fadedForeground: Color
    let tileBackground: Color
    let textScale: CGFloat
    let onSelect: () -> Void
    let onCopyOperation: () -> Void
    /// The operation line as drawn: repeating results marked (`33.3̅…`).
    var presentLine: (HistoryEntry, String) -> String = { $1 }
    @Environment(\.macLocalizationBundle) private var localizationBundle
    @State private var isHovering: Bool = false

    var body: some View {
        let expressionFontSize = 12 * textScale
        let resultFontSize = 16 * textScale

        VStack(alignment: .trailing, spacing: 3) {
            let styled = DisplayRichText.looksLikeMeasurement(entry.displayResult)
            DisplayRichText.text(
                presentLine(entry, "\(entry.displayExpression)\(entry.displayExpression.contains("≈") ? "" : " =")"),
                styled: styled,
                fontSize: expressionFontSize,
                unitScale: DisplayRichText.operationUnitScale
            )
                .font(EnterCalcFont.appFont(size: expressionFontSize))
                .repeatingDecimalBars()
                .foregroundStyle(fadedForeground)
                .frame(maxWidth: .infinity, alignment: .trailing)
            DisplayRichText.text(
                entry.displayResult,
                styled: styled,
                fontSize: resultFontSize,
                unitScale: DisplayRichText.unitScale
            )
                .font(EnterCalcFont.appFont(size: resultFontSize))
                .foregroundStyle(primaryForeground)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(4)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .background(isHovering ? tileBackground : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .onHover { hovering in
            isHovering = hovering
            if hovering { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
        .onTapGesture { onSelect() }
        // A row reuses its result, like a button; keyboard focus and VoiceOver
        // need to know that, since the tap gesture alone is mouse-only (#145).
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onSelect() }
        .focusable(isKeyboardNavigable)
        .focused($isKeyboardFocused)
        .onChange(of: isKeyboardFocused) { _, focused in
            MacHistoryRowFocus.setFocused(focused, in: NSApp.keyWindow)
        }
        .onDisappear {
            if isKeyboardFocused { MacHistoryRowFocus.setFocused(false, in: NSApp.keyWindow) }
        }
        .onKeyPress(.space) { onSelect(); return .handled }
        .contextMenu {
            Button(action: onCopyOperation) {
                Label(macLocalized("history.copyOperation", bundle: localizationBundle), systemImage: "doc.on.doc")
            }
        }
    }
}

// MARK: - Settings Sheet and helpers

// Builds the localized strings shown in the macOS About window (title, version,
// and the credit/attribution text).
enum MacAboutContent {
    static func aboutWindowTitle(bundle: Bundle?) -> String {
        String(format: macLocalized("mac.about.windowTitle", bundle: bundle), appName)
    }

    static var appName: String {
        if let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
           !displayName.isEmpty {
            return displayName
        }

        if let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String,
           !name.isEmpty {
            return name
        }

        return "EnterCalc"
    }

    static func creditAttributedString(bundle: Bundle?) -> AttributedString {
        let part1 = AttributedString(macLocalized("settings.credit.part1", bundle: bundle))
        var linkText = AttributedString(macLocalized("settings.credit.linkText", bundle: bundle))
        linkText.link = URL(string: "https://github.com/tipliai/enterCalc")!
        let middle = AttributedString(macLocalized("settings.credit.middle", bundle: bundle))

        return part1 + linkText + middle
    }

    static func appVersionText(bundle: Bundle?) -> String {
        String(format: macLocalized("settings.credits.version", bundle: bundle), versionString)
    }

    private static var versionString: String {
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !version.isEmpty {
            return version
        }
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           !version.isEmpty {
            return version
        }
        if let envVersion = ProcessInfo.processInfo.environment["WIN_CALC_VERSION"],
           !envVersion.isEmpty {
            return envVersion
        }
        return "Version unavailable"
    }

}

// Content of the separate About window opened from the app menu.
struct MacAboutView: View {
    @Environment(\.macLocalizationBundle) private var localizationBundle

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 72, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                VStack(alignment: .leading, spacing: 6) {
                    Text(MacAboutContent.appName)
                        .font(.system(size: 22))
                    Text(MacAboutContent.appVersionText(bundle: localizationBundle))
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text(macLocalized("settings.credits", bundle: localizationBundle))
                    .font(.system(size: 17))
                Text(MacAboutContent.creditAttributedString(bundle: localizationBundle))
                    .font(.system(size: 15))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()
        }
        .padding(20)
        .frame(minWidth: 420, minHeight: 260, alignment: .topLeading)
    }
}

// Settings overlay form. Edits are bound back to the owning window's settings;
// the parent persists them and re-applies theme/language live.
private struct SettingsSheet: View {
    @Binding var selectedTheme: AppTheme
    @Binding var selectedLanguage: String
    @Binding var usesScientificNotation: Bool
    @Binding var selectedNumberFormat: NumberFormatStyle
    @Binding var selectedCurrencySymbol: String
    @Binding var disablesSwipeDownToRound: Bool
    @Binding var disablesButtonSound: Bool
    let availableLanguages: [LanguageOption]
    let onClose: () -> Void
    /// The accent for the sheet's links (#137); other controls keep their
    /// system colours.
    let accent: Color
    /// The Text Size slider's fill: the accent, or a light gradient blue on dark themes.
    let sliderAccent: Color
    @Environment(\.macLocalizationBundle) private var localizationBundle
    // Global and live: the sheet resizes as the slider moves, which is the preview.
    @AppStorage(TextSizePreference.storageKey) private var storedTextSize = TextSizePreference.system.rawValue

    private var settingsTextScale: CGFloat {
        macTextScale(storedTextSize, for: .body, baseline: 13)
    }

    private var textSizePreference: TextSizePreference {
        TextSizePreference(storedValue: storedTextSize)
    }

    private var usesSystemTextSize: Binding<Bool> {
        Binding(
            get: { textSizePreference.followsSystem },
            set: { followsSystem in
                storedTextSize = (followsSystem ? TextSizePreference.system : .standard).rawValue
            }
        )
    }

    private var textSizeIndex: Binding<Double> {
        Binding(
            get: { Double(textSizePreference.sizeIndex ?? TextSizePreference.sizes.firstIndex(of: .standard) ?? 0) },
            set: { storedTextSize = TextSizePreference.size(atIndex: Int($0.rounded())).rawValue }
        )
    }

    private var settingsTitleSize: CGFloat { (NSFont.systemFontSize + 1) * settingsTextScale }
    private var settingsSectionSize: CGFloat { NSFont.systemFontSize * settingsTextScale }
    private var settingsBodySize: CGFloat { NSFont.systemFontSize * settingsTextScale }
    private var settingsSecondarySize: CGFloat { NSFont.smallSystemFontSize * settingsTextScale }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(macLocalized("settings.title", bundle: localizationBundle))
                    .font(.system(size: settingsTitleSize))
                Spacer()
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: settingsBodySize))
                }
                .buttonStyle(KeyboardPlainButtonStyle(cornerRadius: 7, borderless: true))
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text(macLocalized("settings.close", bundle: localizationBundle)))
            }

            Divider()
                .padding(.top, 16)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker(macLocalized("settings.appearance.label", bundle: localizationBundle), selection: $selectedTheme) {
                            ForEach(AppTheme.allCases, id: \.self) { theme in
                                Text(theme.label(using: localizationBundle)).tag(theme)
                            }
                        }
                        .pickerStyle(.menu)
                        .font(.system(size: settingsBodySize))
                        .id(selectedLanguage) // force refresh of localized labels on change
                        // Tab reaches each control here and Space changes it
                        // (#164): a menu steps to its next option.
                        .keyboardPressable { selectedTheme = nextOption(after: selectedTheme, in: AppTheme.allCases) }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Picker(macLocalized("settings.language.label", bundle: localizationBundle), selection: $selectedLanguage) {
                            ForEach(availableLanguages, id: \.code) { lang in
                                Text(lang.displayName).tag(lang.code)
                            }
                        }
                        .pickerStyle(.menu)
                        .font(.system(size: settingsBodySize))
                        .keyboardPressable { selectedLanguage = nextOption(after: selectedLanguage, in: availableLanguages.map(\.code)) }

                        Picker(macLocalized("settings.currency.symbol", bundle: localizationBundle), selection: $selectedCurrencySymbol) {
                            ForEach(CurrencyCatalog.all) { option in
                                Text(option.symbol).tag(option.symbol)
                            }
                        }
                        .pickerStyle(.menu)
                        .font(.system(size: settingsBodySize))
                        .keyboardPressable { selectedCurrencySymbol = nextOption(after: selectedCurrencySymbol, in: CurrencyCatalog.all.map(\.symbol)) }

                        Picker(macLocalized("settings.numberFormat.style", bundle: localizationBundle), selection: $selectedNumberFormat) {
                            ForEach(NumberFormatStyle.allCases, id: \.self) { style in
                                Text(style.example).tag(style)
                            }
                        }
                        .pickerStyle(.menu)
                        .font(.system(size: settingsBodySize))
                        .keyboardPressable { selectedNumberFormat = nextOption(after: selectedNumberFormat, in: NumberFormatStyle.allCases) }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text(macLocalized("settings.userInterface", bundle: localizationBundle))
                            .font(.system(size: settingsSectionSize))
                        Toggle(macLocalized("settings.textSize.useSystem", bundle: localizationBundle), isOn: usesSystemTextSize)
                            .font(.system(size: settingsBodySize))
                            .keyboardPressable { usesSystemTextSize.wrappedValue.toggle() }

                        if !textSizePreference.followsSystem {
                            LabeledContent(
                                macLocalized("settings.textSize", bundle: localizationBundle),
                                value: macLocalized(textSizePreference.localizationKey, bundle: localizationBundle)
                            )
                            .font(.system(size: settingsBodySize))
                            .accessibilityHidden(true)

                            HStack(spacing: 10) {
                                Image(systemName: "textformat.size.smaller")
                                    .accessibilityHidden(true)
                                Slider(
                                    value: textSizeIndex,
                                    in: 0...Double(TextSizePreference.sizes.count - 1),
                                    step: 1
                                )
                                .tint(sliderAccent)
                                .accessibilityLabel(Text(macLocalized("settings.textSize", bundle: localizationBundle)))
                                .accessibilityValue(Text(macLocalized(textSizePreference.localizationKey, bundle: localizationBundle)))
                                .keyboardAdjustable(
                                    decrement: { textSizeIndex.wrappedValue = max(0, textSizeIndex.wrappedValue - 1) },
                                    increment: {
                                        textSizeIndex.wrappedValue = min(Double(TextSizePreference.sizes.count - 1), textSizeIndex.wrappedValue + 1)
                                    }
                                )
                                Image(systemName: "textformat.size.larger")
                                    .accessibilityHidden(true)
                            }
                            .font(.system(size: settingsBodySize))
                        }
                        Toggle(macLocalized("settings.numberFormat.scientific", bundle: localizationBundle), isOn: $usesScientificNotation)
                            .font(.system(size: settingsBodySize))
                            .keyboardPressable { usesScientificNotation.toggle() }
                        Toggle(macLocalized("settings.buttonSound.disabled", bundle: localizationBundle), isOn: $disablesButtonSound)
                            .font(.system(size: settingsBodySize))
                            .keyboardPressable { disablesButtonSound.toggle() }
                        // The Mac opens rounding with Down Arrow, not a swipe (#154). The
                        // stored setting is shared, so the key name keeps "SwipeDown".
                        Toggle(macLocalized("settings.rounding.disablePressDown", bundle: localizationBundle), isOn: $disablesSwipeDownToRound)
                            .font(.system(size: settingsBodySize))
                            .keyboardPressable { disablesSwipeDownToRound.toggle() }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text(macLocalized("settings.credits", bundle: localizationBundle))
                            .font(.system(size: settingsSectionSize))
                        // Version and the rating link share a row, matching iOS.
                        HStack(spacing: 12) {
                            Text(MacAboutContent.appVersionText(bundle: localizationBundle))
                                .font(.system(size: settingsBodySize))
                                .foregroundStyle(.secondary)

                            Spacer(minLength: 0)

                            Link(
                                macLocalized("settings.feedback", bundle: localizationBundle),
                                destination: SupportLinks.supportURL
                            )
                            .font(.system(size: settingsBodySize))
                            .tint(accent)
                            .keyboardPressable(cornerRadius: 3) { NSWorkspace.shared.open(SupportLinks.supportURL) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.top, 16)
                .padding(.bottom, 20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// Custom slider that selects result rounding precision (significant digits) or
// turns rounding off at the far end.
private struct MacRoundingPanel: View {
    @Environment(\.paneTextScale) private var textScale
    let palette: Palette
    let isEnabled: Bool
    let precision: Int
    let maxPrecision: Int
    /// The rounded result as VoiceOver should say it.
    let spokenValue: String
    let localizationBundle: Bundle?
    let onSelectionChanged: (Int?) -> Void
    let onDisableAndDismiss: () -> Void
    let onDismiss: () -> Void
    @State private var sliderValue: Double
    @State private var isTrashHovering: Bool = false
    @State private var isCloseHovering: Bool = false

    private static let exponentialK: Double = -0.15234446585900155
    private static let exponentialDomainMax: Double = 16
    private static let offStepIndex: Int = 0

    private var maximumStepIndex: Int {
        min(maxPrecision, Int(Self.exponentialDomainMax))
    }

    private var allStepIndices: [Int] {
        Array(Self.offStepIndex...maximumStepIndex)
    }

    init(
        palette: Palette,
        isEnabled: Bool,
        precision: Int,
        maxPrecision: Int,
        spokenValue: String,
        localizationBundle: Bundle?,
        onSelectionChanged: @escaping (Int?) -> Void,
        onDisableAndDismiss: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.palette = palette
        self.isEnabled = isEnabled
        self.precision = precision
        self.maxPrecision = max(0, maxPrecision)
        self.spokenValue = spokenValue
        self.localizationBundle = localizationBundle
        self.onSelectionChanged = onSelectionChanged
        self.onDisableAndDismiss = onDisableAndDismiss
        self.onDismiss = onDismiss
        let initialPosition = MacRoundingPanel.sliderPosition(
            for: MacRoundingPanel.stepIndex(isEnabled: isEnabled, precision: precision, maxPrecision: max(0, maxPrecision))
        )
        _sliderValue = State(initialValue: initialPosition)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            roundingOverlayHeader

            Slider(
                value: Binding(
                    get: { sliderValue },
                    set: { newValue in
                        let clamped = min(max(newValue, 0), 1)
                        let snappedStepIndex = stepIndex(for: clamped)
                        let snappedPosition = sliderPosition(for: snappedStepIndex)
                        guard snappedPosition != sliderValue else { return }
                        sliderValue = snappedPosition
                        onSelectionChanged(digits(for: snappedStepIndex))
                    }
                ),
                in: 0...1
            )
            // Only sliders and links take the accent (#137); every other
            // control keeps its system colours.
            .tint(palette.sliderTint)
            // VoiceOver hears the rounded result, not the slider's position,
            // and steps one decimal place at a time (#145).
            .accessibilityLabel(Text(macLocalized("rounding.title", bundle: localizationBundle)))
            .accessibilityValue(Text(spokenValue))
            .accessibilityAdjustableAction { direction in
                let current = stepIndex(for: sliderValue)
                let next: Int
                switch direction {
                case .increment: next = min(current + 1, maximumStepIndex)
                case .decrement: next = max(current - 1, Self.offStepIndex)
                @unknown default: return
                }
                guard next != current else { return }
                sliderValue = Self.sliderPosition(for: next)
                onSelectionChanged(digits(for: next))
            }

            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    ForEach(allStepIndices, id: \.self) { stepIndex in
                        if stepIndex == Self.offStepIndex {
                            Image(systemName: "power")
                                .paneFont(size: NSFont.smallSystemFontSize)
                                .foregroundStyle(.secondary)
                                .offset(x: offIconOffset(width: geometry.size.width), y: -3)
                        } else {
                            Capsule(style: .continuous)
                                .fill(Color.secondary.opacity(0.35))
                                .frame(width: 2, height: 5)
                                .offset(x: tickOffset(for: stepIndex, width: geometry.size.width))
                        }
                    }
                }
            }
            .frame(height: PaneTextScale.grown(26, by: textScale))
        }
        // The iOS panes' inner padding, the same as the VAT, Tip and UNIT
        // panes (CurrencyToolChrome).
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
        // The background and the reach to the window's edges are drawn by
        // the caller, outside the pane's height limit (MacBottomPaneChrome).
        .onChange(of: precision) { _, newValue in
            sliderValue = sliderPosition(for: Self.stepIndex(isEnabled: isEnabled, precision: newValue, maxPrecision: maxPrecision))
        }
        .onChange(of: isEnabled) { _, newValue in
            sliderValue = sliderPosition(for: Self.stepIndex(isEnabled: newValue, precision: precision, maxPrecision: maxPrecision))
        }
    }

    private var roundingOverlayHeader: some View {
        let headerControlSize = PaneTextScale.grown(32, by: textScale)

        return ZStack {
            Text(macLocalized("rounding.title", bundle: localizationBundle))
                .paneAppFont(size: 15)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, headerControlSize)

            HStack(spacing: 0) {
                disableAndDismissButton
                Spacer(minLength: 0)
                dismissButton
            }
        }
        .frame(minHeight: headerControlSize)
    }

    private var headerIconSize: CGFloat { PaneTextScale.grown(16, by: textScale) }

    private var dismissButton: some View {
        Button(action: onDismiss) {
            Image(systemName: "xmark")
                .paneFont(size: 13)
                .frame(width: headerIconSize, height: headerIconSize, alignment: .center)
                .padding(8)
                .background(isCloseHovering ? palette.headerHover : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(KeyboardPlainButtonStyle(cornerRadius: 7, borderless: true))
        .foregroundStyle(palette.textSecondary)
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .help(macLocalized("close", bundle: localizationBundle))
        .accessibilityLabel(Text(macLocalized("close", bundle: localizationBundle)))
        .onHover { hovering in
            isCloseHovering = hovering
        }
    }

    private var disableAndDismissButton: some View {
        Button(action: onDisableAndDismiss) {
            Image(systemName: "trash")
                .paneFont(size: 13)
                .frame(width: headerIconSize, height: headerIconSize, alignment: .center)
                .padding(8)
                .background(isTrashHovering ? palette.headerHover : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(KeyboardPlainButtonStyle(cornerRadius: 7, borderless: true))
        .foregroundStyle(palette.textSecondary)
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .help(macLocalized("rounding.remove", bundle: localizationBundle))
        .accessibilityLabel(Text(macLocalized("rounding.remove", bundle: localizationBundle)))
        .onHover { hovering in
            isTrashHovering = hovering
            if hovering {
                NSCursor.disappearingItem.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    private func sliderPosition(for stepIndex: Int) -> Double {
        Self.sliderPosition(for: stepIndex)
    }

    private func stepIndex(for normalizedPosition: Double) -> Int {
        let clamped = min(max(normalizedPosition, 0), 1)
        if allStepIndices.isEmpty {
            return Self.offStepIndex
        }

        var nearestStepIndex = allStepIndices[0]
        var nearestDistance = abs(clamped - sliderPosition(for: nearestStepIndex))

        for candidate in allStepIndices.dropFirst() {
            let candidateDistance = abs(clamped - sliderPosition(for: candidate))
            if candidateDistance < nearestDistance {
                nearestDistance = candidateDistance
                nearestStepIndex = candidate
            }
        }

        return nearestStepIndex
    }

    private func digits(for stepIndex: Int) -> Int? {
        guard stepIndex != Self.offStepIndex else { return nil }
        return min(stepIndex, min(maxPrecision, Int(Self.exponentialDomainMax)))
    }

    private func tickOffset(for stepIndex: Int, width: CGFloat) -> CGFloat {
        markerOffset(for: stepIndex, width: width, markerWidth: 2)
    }

    private static func stepIndex(isEnabled: Bool, precision: Int, maxPrecision: Int) -> Int {
        guard isEnabled else { return offStepIndex }
        return min(max(precision, 1), min(maxPrecision, Int(exponentialDomainMax)))
    }

    private func offIconOffset(width: CGFloat) -> CGFloat {
        markerOffset(for: Self.offStepIndex, width: width, markerWidth: 14)
    }

    private func markerOffset(for stepIndex: Int, width: CGFloat, markerWidth: CGFloat) -> CGFloat {
        let trackLeadingInset: CGFloat = 10
        let trackTrailingInset: CGFloat = 10
        let usableWidth = max(width - trackLeadingInset - trackTrailingInset, 0)
        let centerX = trackLeadingInset + CGFloat(sliderPosition(for: stepIndex)) * usableWidth
        return centerX - markerWidth * 0.5
    }

    // Maps a rounding step index to a 0...1 track position on an exponential
    // curve, so low-precision steps (the common cases) get more travel.
    private static func sliderPosition(for stepIndex: Int) -> Double {
        let boundedStepIndex = min(max(stepIndex, 0), Int(exponentialDomainMax))
        let value = Double(boundedStepIndex)
        let denominator = exp(exponentialK * exponentialDomainMax) - 1
        if denominator == 0 {
            return 0
        }

        let normalized = (exp(exponentialK * value) - 1) / denominator
        return min(max(normalized, 0), 1)
    }
}

// A selectable UI language: its locale code and the name shown in the picker.
private struct LanguageOption {
    let code: String
    let displayName: String
}

// User-selectable theme. `blue` is a dark-based custom palette, so it reports a
// dark color scheme to the system while supplying its own colors.
private enum AppTheme: String, CaseIterable {
    case system
    case light
    case dark
    case blue

    func label(using localizationBundle: Bundle?) -> String {
        switch self {
        case .system: return macLocalized("settings.theme.system", bundle: localizationBundle)
        case .light: return macLocalized("settings.theme.light", bundle: localizationBundle)
        case .dark: return macLocalized("settings.theme.dark", bundle: localizationBundle)
        case .blue: return macLocalized("settings.theme.blue", bundle: localizationBundle)
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system:
            return nil
        case .light:
            return .light
        case .dark:
            return .dark
        case .blue:
            return .dark
        }
    }

    func palette(using systemColorScheme: ColorScheme, increasedContrast: Bool = false) -> Palette {
        let basePalette: Palette
        switch self {
        case .light:
            basePalette = .light
        case .dark:
            basePalette = .dark
        case .blue:
            basePalette = .blue
        case .system:
            basePalette = Palette.forScheme(systemColorScheme)
        }

        let isDarkLike = self == .dark || self == .blue || (self == .system && systemColorScheme == .dark)
        let isBlueLike = self == .blue
        return increasedContrast
            ? basePalette.adjustedForIncreasedContrast(isDarkLike: isDarkLike, isBlueLike: isBlueLike)
            : basePalette
    }
}

private extension CalculatorWindowView {
    static func loadStoredSettings(from defaults: UserDefaults = .standard) -> CalculatorScreenSettings {
        CalculatorScreenSettingsPersistence.load(from: defaults)
    }

    func currentWindow() -> NSWindow? {
        windowReference ?? NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first
    }

    func makeSettingsSheet() -> SettingsSheet {
        SettingsSheet(
            selectedTheme: Binding(
                get: { currentTheme },
                set: { newValue in
                    updateWindowSettings { $0.themeRawValue = newValue.rawValue }
                    applyTheme(newValue)
                }
            ),
            selectedLanguage: Binding(
                get: { windowSettings.languageCode },
                set: { newValue in
                    updateWindowSettings { $0.languageCode = newValue }
                    applyLanguage(newValue)
                }
            ),
            usesScientificNotation: Binding(
                get: { windowSettings.usesScientificNotation },
                set: { newValue in
                    updateWindowSettings { $0.usesScientificNotation = newValue }
                    viewModel.setScientificNotationEnabled(newValue)
                }
            ),
            selectedNumberFormat: Binding(
                get: { currentNumberFormatStyle },
                set: { newValue in
                    updateWindowSettings { $0.numberFormatStyleRawValue = newValue.rawValue }
                    viewModel.setNumberFormatStyle(newValue)
                }
            ),
            selectedCurrencySymbol: Binding(
                get: { windowSettings.currencySymbol },
                set: { newValue in
                    updateWindowSettings { $0.currencySymbol = newValue }
                    // Re-label a value already on screen so the change is
                    // visible immediately rather than only on the next entry.
                    if viewModel.activeCurrencySymbol != nil {
                        viewModel.inputCurrencySymbol(newValue)
                    }
                }
            ),
            disablesSwipeDownToRound: Binding(
                get: { windowSettings.disablesSwipeDownToRound },
                set: { newValue in
                    updateWindowSettings { $0.disablesSwipeDownToRound = newValue }
                }
            ),
            disablesButtonSound: Binding(
                get: { windowSettings.disablesButtonSound },
                set: { newValue in
                    updateWindowSettings { $0.disablesButtonSound = newValue }
                }
            ),
            availableLanguages: availableLanguageOptions(),
            onClose: { closeSettingsOverlay() },
            accent: palette.foregroundAccent,
            sliderAccent: palette.sliderTint
        )
    }

    func backingScaleFactor(for window: NSWindow?) -> CGFloat {
        let scale = window?.screen?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? fallbackBackingScaleFactor
        return max(scale, 1)
    }

    func minimumWindowFrameSize() -> CGSize {
        CGSize(
            width: minimumWindowWidthPoints,
            height: minimumWindowHeightPoints
        )
    }

    func minimumContentSize(window: NSWindow?) -> CGSize {
        let minimumFrameSize = minimumWindowFrameSize()
        guard let window else { return minimumFrameSize }
        return window.contentRect(forFrameRect: NSRect(origin: .zero, size: minimumFrameSize)).size
    }

    func startOperatorIntroAnimation() {
        let revealDuration: Double = 0.46
        let fadeDelay: Double = 0.48
        let fadeDuration: Double = 0.22
        operatorRevealProgress = 0.0
        operatorAnimFadeOpacity = 1.0
        guard !reduceMotionEnabled else {
            operatorRevealProgress = 4.0
            operatorAnimFadeOpacity = 0.0
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            withAnimation(.linear(duration: revealDuration)) {
                operatorRevealProgress = 4.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + fadeDelay) {
                withAnimation(.easeIn(duration: fadeDuration)) {
                    operatorAnimFadeOpacity = 0.0
                }
            }
        }
    }

    func updateHistoryVisibility(for width: CGFloat) {
        let shouldUseCompactOverlay = width <= compactHistoryWidthThreshold

        if shouldUseCompactOverlay {
            if showHistory {
                showHistory = false
                setHistoryOverlayVisible(true)
            }
            return
        }

        if showHistoryOverlay {
            showHistory = true
            setHistoryOverlayVisible(false)
        }
    }

    func handleHistoryToggle() {
        logUI("handleHistoryToggle start showHistory=\(showHistory) width=\(currentWidth) keyWindow#\(NSApp.keyWindow?.windowNumber ?? -1)")
        if showHistory {
            showHistory = false
            storedHistoryOpen = showHistory
            logUI("handleHistoryToggle closing history; frame=\(NSApp.keyWindow?.frame.debugDescription ?? "<nil>")")
            return
        }

        showHistory = true
        storedHistoryOpen = showHistory
        logUI("handleHistoryToggle opening history; frame=\(NSApp.keyWindow?.frame.debugDescription ?? "<nil>")")
    }

    func storeWindowSize() {
        guard let window = currentWindow() else { return }
        storedWindowWidth = Double(window.frame.width)
        storedWindowHeight = Double(window.frame.height)
        storedHistoryOpen = showHistory
        storedHistoryOverlayHeight = historyOverlayHeight.map(Double.init) ?? 0
    }

    func applyStoredWindowSizeIfNeeded() {
        guard let window = currentWindow() else { return }
        guard !appliedStoredSize else { return }
        let minimumFrameSize = minimumWindowFrameSize()
        if storedWindowWidth > 0 && storedWindowHeight > 0 {
            var frame = window.frame
            frame.size.width = max(CGFloat(storedWindowWidth), minimumFrameSize.width)
            frame.size.height = max(CGFloat(storedWindowHeight), minimumFrameSize.height)
            window.setFrame(frame, display: true, animate: false)
            currentWidth = frame.size.width
        } else {
            var frame = window.frame
            let targetSize = minimumWindowFrameSize()
            if frame.size.width != targetSize.width || frame.size.height != targetSize.height {
                frame.size.width = targetSize.width
                frame.size.height = targetSize.height
                window.setFrame(frame, display: true, animate: false)
                currentWidth = frame.size.width
            }
        }
        showHistory = storedHistoryOpen
        userToggledHistory = storedHistoryOpen
        historyOverlayHeight = loadStoredHistoryOverlayHeight()
        appliedStoredSize = true
    }

    func loadStoredHistoryOverlayHeight() -> CGFloat? {
        guard storedHistoryOverlayHeight > 0 else { return nil }
        return CGFloat(storedHistoryOverlayHeight)
    }

    func persistHistoryOverlayHeight(_ height: CGFloat?) {
        storedHistoryOverlayHeight = height.map(Double.init) ?? 0
    }

    func updateWindowMinSize() {
        guard let window = currentWindow() else { return }
        let minimumFrameSize = minimumWindowFrameSize()
        let minimumContentSize = minimumContentSize(window: window)

        window.contentMinSize = minimumContentSize

        if window.frame.width < minimumFrameSize.width || window.frame.height < minimumFrameSize.height {
            var frame = window.frame
            frame.size.width = max(frame.size.width, minimumFrameSize.width)
            frame.size.height = max(frame.size.height, minimumFrameSize.height)
            window.setFrame(frame, display: true, animate: false)
            currentWidth = frame.size.width
        }
    }

    func focusCurrentWindow() {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            if let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first {
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    func focusNewestWindowSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            NSApp.activate(ignoringOtherApps: true)
            let newest = NSApp.windows.max(by: { $0.windowNumber < $1.windowNumber })
            if let window = newest {
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(window.contentView)
            }
        }
    }

    func updateWindowSettings(_ update: (inout CalculatorScreenSettings) -> Void) {
        var updated = windowSettings
        update(&updated)
        guard updated != windowSettings else { return }
        windowSettings = updated
        persistWindowSettings(updated)
    }

    /// One press of Shift + Up/Down. Points rather than a fraction of the
    /// multiplier so the step feels the same at any window size.
    static let keyboardDisplayResizeStep: CGFloat = 20

    /// Grows (positive) or shrinks (negative) the display by `points`, taking
    /// the space from the keypad. Returns false when already at the limit so the
    /// key is not swallowed and the system can give its usual feedback.
    func adjustDisplayHeightFromKeyboard(byPoints points: CGFloat) -> Bool {
        // Before first layout there is nothing to measure against.
        let reference = lastDefaultKeypadHeight
        guard reference > 1 else { return false }

        let current = activeKeypadHeightMultiplier()
        // A bigger display means a smaller keypad, hence the inverted sign.
        let proposed = current - Double(points / reference)
        let clamped = min(max(proposed, Self.minimumKeypadHeightMultiplier), Self.maximumKeypadHeightMultiplier)
        guard abs(clamped - current) > 0.0001 else { return false }

        // Not animated: the step should land immediately, like dragging does.
        liveKeypadHeightMultiplier = nil
        updateWindowSettings { $0.keypadHeightMultiplier = clamped }
        return true
    }

    static let minimumKeypadHeightMultiplier: Double = 0.5
    static let maximumKeypadHeightMultiplier: Double = 1.0

    func activeKeypadHeightMultiplier() -> Double {
        let liveOrStored = liveKeypadHeightMultiplier ?? windowSettings.keypadHeightMultiplier
        return min(max(liveOrStored, Self.minimumKeypadHeightMultiplier), Self.maximumKeypadHeightMultiplier)
    }

    func persistWindowSettings(_ settings: CalculatorScreenSettings) {
        CalculatorScreenSettingsPersistence.persist(settings)
    }

    func applyCurrentWindowSettings() {
        // Re-read the system setting on the same triggers that reapply the rest
        // of the window state, so a missed appearance notification self-corrects
        // the next time the window appears or becomes key.
        systemAppearance.refresh()
        applyTheme(currentTheme)
        applyLanguage(windowSettings.languageCode)
        viewModel.setScientificNotationEnabled(windowSettings.usesScientificNotation)
        viewModel.setNumberFormatStyle(currentNumberFormatStyle)
        viewModel.restoreMeasurementSettings(
            MeasurementDisplaySettings(serialized: windowSettings.measurementSettings, numberStyle: currentNumberFormatStyle)
        )
    }

    func normalizeWindowLanguageIfNeeded() {
        guard !isDefaultLocalizationSelection(windowSettings.languageCode) else {
            return
        }

        let resolvedCode = resolvedLocalizationCode(for: windowSettings.languageCode)
        if windowSettings.languageCode != resolvedCode {
            updateWindowSettings { $0.languageCode = resolvedCode }
        }
    }

    func availableLanguageOptions() -> [LanguageOption] {
        let resolvedDefaultCode = resolvedLocalizationCode()
        let defaultOption = LanguageOption(
            code: defaultLocalizationSelectionCode,
            displayName: String(
                format: macLocalized("settings.language.defaultOption", bundle: currentLocalizationBundle),
                localizationDisplayName(for: resolvedDefaultCode)
            )
        )

        let explicitOptions = supportedLocalizationCodes().map { code in
            LanguageOption(code: code, displayName: localizationDisplayName(for: code).capitalized)
        }.sorted { $0.displayName < $1.displayName }

        return [defaultOption] + explicitOptions
    }

    func applyTheme(_ theme: AppTheme) {
        let appearance: NSAppearance?
        switch theme {
        case .system:
            appearance = nil
        case .light:
            appearance = NSAppearance(named: .aqua)
        case .dark:
            appearance = NSAppearance(named: .darkAqua)
        case .blue:
            appearance = NSAppearance(named: .darkAqua)
        }

        windowReference?.appearance = appearance
    }

    func applyLanguage(_ code: String) {
        languageOverrideBundle = isDefaultLocalizationSelection(code) ? nil : localizationBundle(for: code)
        viewModel.refreshLocalization()
    }
}

// Publishes the system-wide Light/Dark setting so the `system` theme can resolve
// its palette without going through `@Environment(\.colorScheme)`.
//
// The environment value reflects the appearance actually applied to the window,
// which the other themes override directly (`applyTheme`). When that override is
// removed, AppKit does not necessarily re-resolve the hosting view's effective
// appearance before SwiftUI reads it again, so the ambient value can stay on the
// previous theme while native chrome has already moved to the system one.
// The application's effective appearance sidesteps that: the app only ever sets
// window appearances, never `NSApp.appearance`, so `NSApp.effectiveAppearance` is
// the system's Light/Dark setting and cannot report back an override this app
// applied. It replaces reading `AppleInterfaceStyle` from the global defaults
// domain, which the privacy manifest's UserDefaults reason (CA92.1) doesn't allow.
private final class SystemAppearanceMonitor: ObservableObject {
    // Every calculator window resolves the same system setting, so they share one
    // monitor rather than each registering its own observer.
    static let shared = SystemAppearanceMonitor()

    @Published private(set) var colorScheme: ColorScheme

    private var observation: NSKeyValueObservation?

    init() {
        colorScheme = Self.resolveColorScheme()
        observation = NSApplication.shared.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.refresh()
            }
        }
    }

    deinit {
        observation?.invalidate()
    }

    func refresh() {
        let resolved = Self.resolveColorScheme()
        guard resolved != colorScheme else { return }
        colorScheme = resolved
    }

    private static func resolveColorScheme() -> ColorScheme {
        let name = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        let resolved = SystemAppearance.colorScheme(forAppearanceName: name?.rawValue)
        DebugLog.emit("Theme", "system appearance \(name?.rawValue ?? "nil") resolved=\(resolved)")
        return resolved
    }
}

// Tiny representable view used purely to obtain the hosting NSWindow, which
// SwiftUI doesn't otherwise expose, for sizing and appearance updates.
private struct CalculatorWindowResolver: NSViewRepresentable {
    let onResolve: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            onResolve(view?.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            onResolve(nsView?.window)
        }
    }
}

/// The rounding pane's background treatment, shared by the VAT and Tip panes:
/// the fill runs past the window's content inset to the edges, with rounded
/// top corners, so all three panes sit the same way.
private struct MacToolPaneBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .top)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A bottom pane's background, drawn edge to edge: across the window's full
/// width and down to its bottom edge, past the 8pt margin the calculator sits
/// in. Applied outside `paneHeightLimit`, so a pane that scrolls (large text
/// in a short window) keeps its full width, its rounded top corners and its
/// reach to the bottom; inside the scroll view they were clipped to the
/// margin.
private struct MacBottomPaneChrome: ViewModifier {
    let color: Color

    func body(content: Content) -> some View {
        content
            .background(color)
            .clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: 10,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 10,
                    style: .continuous
                )
            )
            .padding(.horizontal, -8)
            .padding(.bottom, -8)
    }
}


/// Numbers the open calculator windows 1, 2, 3... for VoiceOver (#145). A new
/// window takes the lowest free number, so closing Window 2 and opening another
/// gives a new Window 2.
@MainActor
enum MacWindowNumbers {
    private static var taken: Set<Int> = []

    static var openCount: Int { taken.count }

    static func claim() -> Int {
        var number = 1
        while taken.contains(number) { number += 1 }
        taken.insert(number)
        return number
    }

    static func release(_ number: Int?) {
        guard let number else { return }
        taken.remove(number)
    }
}


/// Which window has a history row with keyboard focus, so that window's key
/// monitor lets Space reach the row (#145). Per window: another window's
/// keys are never affected.
@MainActor
enum MacHistoryRowFocus {
    private static weak var focusedWindow: NSWindow?

    static func setFocused(_ focused: Bool, in window: NSWindow?) {
        if focused {
            focusedWindow = window
        } else if focusedWindow === window || window == nil {
            focusedWindow = nil
        }
    }

    static func isFocused(in window: NSWindow?) -> Bool {
        guard let window else { return false }
        return focusedWindow === window
    }
}
