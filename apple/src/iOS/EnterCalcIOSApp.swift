import SwiftUI
// Provides the requestReview environment action used for the in-app prompt.
import StoreKit
#if canImport(UIKit)
import UIKit
#if canImport(CoreHaptics)
import CoreHaptics
#endif
#if canImport(CoreMotion)
import CoreMotion
#endif

// Centralizes iOS haptic feedback. Prepared generators are reused per gesture
// so the Taptic Engine warms up. On devices without haptics, regular keys fall
// back to a click sound; the Enter key is skipped here since its sound is played
// separately by the caller.
@MainActor
private enum IOSActionHaptics {
    static let keyPressImpact = UIImpactFeedbackGenerator(style: .light)
    static let lightImpact = UIImpactFeedbackGenerator(style: .light)
    static let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    static let successNotification = UINotificationFeedbackGenerator()
    static let supportsHaptics: Bool = {
#if canImport(CoreHaptics)
        CHHapticEngine.capabilitiesForHardware().supportsHaptics
#else
        true
#endif
    }()
    // `prepare()` warms the Taptic Engine, which takes time the system does not
    // have if it is called in the same breath as the feedback. Preparing after
    // firing warms the engine for the *next* press instead of adding work to
    // this one, which is what the API is for.
    static func performKeyPress(isEnterKey: Bool = false) {
        guard supportsHaptics else {
            if !isEnterKey {
                playFallbackClick(isEnterKey: false)
            }
            return
        }

        keyPressImpact.impactOccurred(intensity: 1.0)
        keyPressImpact.prepare()
    }

    static func perform(emphasized: Bool) {
        if emphasized {
            mediumImpact.impactOccurred(intensity: 1)
            successNotification.notificationOccurred(.success)
            mediumImpact.prepare()
            successNotification.prepare()
        } else {
            lightImpact.impactOccurred(intensity: 1.0)
            lightImpact.prepare()
        }
    }

    static func playFallbackClick(isEnterKey: Bool = false) {
        if isEnterKey {
            CalculatorButtonSound.playEnterClick()
        } else {
            CalculatorButtonSound.playClick()
        }
    }
}
#endif
import EnterCalcCore

// Caches whether haptics are switched off, so the key-press path does not touch
// UserDefaults on every tap. The stored value is only changed from Settings, and
// UserDefaults posts a notification when it does.
@MainActor
final class IOSHapticsPreference {
    static let shared = IOSHapticsPreference()

    private static let key = "settings.haptics.disabled"
    private static let legacyKey = "settings.haptics.actions"

    private(set) var isDisabled: Bool
    private var observer: NSObjectProtocol?

    private init() {
        isDisabled = Self.readFromDefaults()
        // Covers changes made inside the app. Changes made in the Settings app
        // are a separate process and do not post here, which is why the scene
        // also refreshes this on becoming active.
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func refresh() {
        isDisabled = Self.readFromDefaults()
    }

    private static func readFromDefaults() -> Bool {
        let defaults = UserDefaults.standard

        if defaults.object(forKey: key) != nil {
            return defaults.bool(forKey: key)
        }

        // Older builds stored the inverse under a different key.
        if let legacyUsesActionHaptics = defaults.object(forKey: legacyKey) as? Bool {
            return !legacyUsesActionHaptics
        }

        return false
    }
}

// Snapshot of a hardware-keyboard press, decoupled from UIKit so the SwiftUI
// layer can route it without importing UIPress everywhere.
struct IOSHardwareKeyEvent {
    let characters: String?
    let charactersIgnoringModifiers: String?
    let keyCode: UIKeyboardHIDUsage?
    let modifierFlags: UIKeyModifierFlags
}

private func debugKeyCharacters(_ text: String?) -> String {
    guard let text else { return "nil" }
    if text.isEmpty { return "\"\"[]" }
    let scalarList = text.unicodeScalars
        .map { "U+\(String($0.value, radix: 16, uppercase: true))" }
        .joined(separator: ",")
    return "\"\(text)\"[\(scalarList)]"
}

// Bridges an invisible UIKit first-responder view into SwiftUI so external
// keyboard presses can be captured (SwiftUI alone can't see raw key events).
struct IOSHardwareKeyCaptureView: UIViewRepresentable {
    let isEnabled: Bool
    let onKeyPress: (IOSHardwareKeyEvent) -> Bool

    func makeUIView(context: Context) -> IOSHardwareKeyCaptureUIView {
        let view = IOSHardwareKeyCaptureUIView()
        view.backgroundColor = .clear
        view.onKeyPress = onKeyPress
        view.isCaptureEnabled = isEnabled
        return view
    }

    func updateUIView(_ uiView: IOSHardwareKeyCaptureUIView, context: Context) {
        uiView.onKeyPress = onKeyPress
        if uiView.isCaptureEnabled != isEnabled {
            uiView.isCaptureEnabled = isEnabled
        }
    }
}

// The backing view that becomes first responder to receive key presses. It
// forwards each press to onKeyPress and lets UIKit handle anything unhandled.
final class IOSHardwareKeyCaptureUIView: UIView {
    var onKeyPress: ((IOSHardwareKeyEvent) -> Bool)?
    var isCaptureEnabled: Bool = true {
        didSet {
            guard oldValue != isCaptureEnabled else { return }
            updateFirstResponderStatus()
        }
    }

    override var canBecomeFirstResponder: Bool {
        isCaptureEnabled
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateFirstResponderStatus()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard isCaptureEnabled else {
            super.pressesBegan(presses, with: event)
            return
        }

        var unhandledPresses = Set<UIPress>()

        for press in presses {
            guard let key = press.key else {
                unhandledPresses.insert(press)
                continue
            }

            let keyEvent = IOSHardwareKeyEvent(
                characters: key.characters,
                charactersIgnoringModifiers: key.charactersIgnoringModifiers,
                keyCode: key.keyCode,
                modifierFlags: key.modifierFlags
            )

            DebugLog.emit(
                "KEY",
                "iOS press received code:\(key.keyCode.rawValue) modifiers:\(key.modifierFlags.rawValue) chars:\(debugKeyCharacters(key.characters)) charsNoMods:\(debugKeyCharacters(key.charactersIgnoringModifiers))"
            )
            let handled = onKeyPress?(keyEvent) == true
            DebugLog.emit("KEY", "iOS press handled:\(handled)")

            if !handled {
                unhandledPresses.insert(press)
            }
        }

        if !unhandledPresses.isEmpty {
            super.pressesBegan(unhandledPresses, with: event)
        }
    }

    private func updateFirstResponderStatus() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.window != nil else { return }

            if self.isCaptureEnabled {
                if !self.isFirstResponder {
                    self.becomeFirstResponder()
                }
            } else if self.isFirstResponder {
                self.resignFirstResponder()
            }
        }
    }
}

// App entry point. Registers the bundled fonts and wires the menu/keyboard
// commands to the focused calculator action context.
@main
struct EnterCalcIOSApp: App {
    @FocusedValue(\.calculatorActions) private var actionContext

    init() {
    EnterCalcFont.registerIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            EnterCalcIOSView()
                .iPadWindowMinimumSize()
                .appTextSize()
        }
        .defaultSize(
            width: IOSLayoutMetrics.defaultPadWindowSize.width,
            height: IOSLayoutMetrics.defaultPadWindowSize.height
        )
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .pasteboard) {
                Button(localized("copy")) {
                    actionContext?.copy()
                }
                .keyboardShortcut("c", modifiers: [.command])
                .disabled(actionContext == nil)

                Button(localized("paste")) {
                    actionContext?.paste()
                }
                .keyboardShortcut("v", modifiers: [.command])
                .disabled(actionContext == nil)
            }

            CommandGroup(after: .pasteboard) {
                Button(localized("history.copyOperation")) {
                    actionContext?.copyOperation()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(actionContext?.canCopyOperation != true)
            }

            CommandGroup(replacing: .undoRedo) {
                Button(localized("undo")) {
                    actionContext?.undo()
                }
                .keyboardShortcut("z", modifiers: [.command])
                .disabled(actionContext?.canUndo != true)

                Button(localized("redo")) {
                    actionContext?.redo()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(actionContext?.canRedo != true)

                Button(localized("clear")) {
                    actionContext?.clear()
                }
                .keyboardShortcut(.escape, modifiers: [])
                .disabled(actionContext == nil)

                Button(localized("clear.all.command")) {
                    actionContext?.clearAll()
                }
                .keyboardShortcut(.delete, modifiers: [.command])
                .disabled(actionContext == nil)
            }

            CommandGroup(after: .toolbar) {
                Button {
                    actionContext?.toggleHistoryPanel?()
                } label: {
                    Label(localized("history.toggle"), systemImage: "clock.arrow.circlepath")
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(actionContext?.toggleHistoryPanel == nil)

                Button {
                    actionContext?.toggleRoundingPanel?()
                } label: {
                    Label(localized("rounding.toggle"), systemImage: "slider.horizontal.below.rectangle")
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(actionContext?.toggleRoundingPanel == nil)

                Divider()

                // Also the only way to resize the display without touch: the
                // split between display and keypad is otherwise drag-only.
                Button {
                    actionContext?.growDisplayArea?()
                } label: {
                    Label(localized("display.grow"), systemImage: "arrow.up.and.down")
                }
                // Down grows the display, as if pulling its edge down (#164).
                .keyboardShortcut(.downArrow, modifiers: [.shift])
                .disabled(actionContext?.growDisplayArea == nil)

                Button {
                    actionContext?.shrinkDisplayArea?()
                } label: {
                    Label(localized("display.shrink"), systemImage: "arrow.up.and.down")
                }
                .keyboardShortcut(.upArrow, modifiers: [.shift])
                .disabled(actionContext?.shrinkDisplayArea == nil)

                Divider()

                // The arrow names the page to go to: Shift + Right shows the page
                // on the right, as Ctrl + Right does for Spaces. #83 first had
                // it follow the swipe's finger direction instead, which read as
                // inverted on a keyboard in QA.
                Button {
                    actionContext?.goToPreviousScreen?()
                } label: {
                    Label(localized("screen.previous"), systemImage: "chevron.left")
                }
                .keyboardShortcut(.leftArrow, modifiers: [.shift])
                .disabled(actionContext?.goToPreviousScreen == nil)

                Button {
                    actionContext?.goToNextScreen?()
                } label: {
                    Label(localized("screen.next"), systemImage: "chevron.right")
                }
                .keyboardShortcut(.rightArrow, modifiers: [.shift])
                .disabled(actionContext?.goToNextScreen == nil)

                // Two calculators side by side: the arrow names the one to
                // give the keyboard to (#168, #172).
                Button {
                    actionContext?.selectLeftCalculator?()
                } label: {
                    Label(localized("a11y.half.leftCalculator"), systemImage: "1.circle")
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command])
                .disabled(actionContext?.selectLeftCalculator == nil)

                Button {
                    actionContext?.selectRightCalculator?()
                } label: {
                    Label(localized("a11y.half.rightCalculator"), systemImage: "2.circle")
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command])
                .disabled(actionContext?.selectRightCalculator == nil)

                Divider()

                Menu(localized("calculator.mode.menu")) {
                    ModeMenuItems(context: actionContext) { localized($0.localizationKey) }
                }
            }
        }
    }
}

// Root view hosting the calculator. Owns the per-screen store, persisted
// settings, and the transient animation/overlay state for the iOS UI.
struct EnterCalcIOSView: View {
    @StateObject private var screenStore = CalculatorScreenStore(
        homeSettings: CalculatorScreenSettings(
            themeRawValue: AppTheme.system.rawValue,
            languageCode: defaultLocalizationSelectionCode,
            usesScientificNotation: true,
            numberFormatStyleRawValue: NumberFormatStyle.detected().rawValue,
            disablesSwipeDownToRound: false,
            disablesButtonSound: false,
            keypadHeightMultiplier: 1.0
        )
    )
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.requestReview) private var requestReview
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotionEnabled
    // @ScaledMetric snaps its value to the pixel grid (0.5 pt on a 2x iPhone
    // SE), so a base of 1.0 rounded every size below Large back to 1 and moved
    // in coarse steps above it. Scaling the text style's own default point
    // size, a whole number at every Dynamic Type size, and dividing gives exact
    // ratios, as TextSizePreference.relativeScale does (14/17 at Extra Small),
    // and exactly 1 at the default size.
    @ScaledMetric(relativeTo: .largeTitle) private var displayDynamicTypePointSize: CGFloat = 34
    @ScaledMetric(relativeTo: .body) private var bodyDynamicTypePointSize: CGFloat = 17
    private var displayDynamicTypeScale: CGFloat { displayDynamicTypePointSize / 34 }
    private var modeLabelDynamicTypeScale: CGFloat { bodyDynamicTypePointSize / 17 }
    private var paneDynamicTypeScale: CGFloat { bodyDynamicTypePointSize / 17 }
    @AppStorage(TextSizePreference.storageKey) private var storedTextSize = TextSizePreference.system.rawValue
    @State private var activeOverlay: IOSOverlayPane? = nil
    @State private var showSettingsSheet: Bool = false
    /// Live hold-and-drag reassignment of a configurable key, if one is running.
    @State private var functionChooser: FunctionKeyChooserSession? = nil
    // Currency-mode tool settings (#92). Session state rather than a stored
    // preference: they belong to the calculation in progress, the same way the
    // currency symbol itself does.
    // Rates and edited presets are kept across launches (#124). The VAT rate
    // starts on the region's standard rate until one is chosen.
    @AppStorage(RateToolPreferences.vatRateKey) private var storedVATRate = ""
    @AppStorage(RateToolPreferences.vatPresetOverridesKey) private var storedVATPresetOverrides = ""
    @AppStorage(RateToolPreferences.tipRateKey) private var storedTipRate = ""
    @AppStorage(RateToolPreferences.tipPresetOverridesKey) private var storedTipPresetOverrides = ""
    @StateObject private var rateEditor = RateEditor()
    @State private var sessionVATRate: Decimal?
    @State private var sessionTipRate: Decimal?
    @State private var vatRemovesTax: Bool = false
    @State private var counterRotatesForUpsideDownPortrait: Bool = false
    /// The iPhone Duo's inner display asked the scene for an orientation,
    /// which the front display has to give back (#169).
    @State private var holdsInnerDisplayOrientation: Bool = false
    /// The iPhone Duo's fold position as last laid out, for the actions that
    /// depend on it (#168).
    @State private var foldPosture: IOSFoldPosture = .none
    /// Whether the layout last laid out has room for two calculators side
    /// by side: the iPad in landscape, wide enough for two (#172).
    @State private var layoutSupportsTwoCalculators: Bool = false
    /// With two calculators side by side (#168), the half touched last: typed
    /// keys, the panes and the settings sheet go to its screen.
    @State private var focusedHalf: DuoHalf = .right
    /// Until when touches leave `focusedHalf` alone: the press that opens the
    /// left half ends on the right half, and must not take the focus back.
    @State private var focusLockedUntil: Date = .distantPast
    /// Halves whose pager must not move through the current update: the
    /// other half closed a screen that this one was not showing (#168).
    @State private var halvesHoldingStill: Set<DuoHalf> = []
    @State private var settingsSheetDismissedAt: Date = .distantPast
    @State private var flashCopy: Bool = false
    @State private var showCopyToast: Bool = false
    @State private var copyToastDismissWorkItem: DispatchWorkItem?
    @State private var copyStreakActive: Bool = false
    /// The screen whose display flashes on copy; with two calculators side
    /// by side the other keeps still (#168).
    @State private var copyFlashScreenID: UUID?
    @State private var copyStreakTravel: CGFloat = 1.35
    /// The shimmer's tilt, read only by `DisplayShimmerTilt`: device motion
    /// changes it 30 times a second, and as state here it re-ran this whole
    /// view each time, rebuilding the open mode menu so its items could not be
    /// chosen on a real iPhone (#183).
    @State private var displayShimmerMotion = DisplayShimmerMotion()
    private var displayShimmerParallaxOffset: CGSize {
        get { displayShimmerMotion.offset }
        nonmutating set { displayShimmerMotion.offset = newValue }
    }
    private var displayShimmerAngleDegrees: Double {
        get { displayShimmerMotion.angle }
        nonmutating set { displayShimmerMotion.angle = newValue }
    }
    @State private var displayShimmerIntroActive: Bool = false
    @State private var displayFallbackParallaxAnimating: Bool = false
#if canImport(CoreMotion)
    @State private var displayMotionManager = CMMotionManager()
#endif
    @State private var operatorRevealProgress: Double = 0.0
    @State private var operatorAnimFadeOpacity: Double = 1.0
    /// The screen the intro animation plays on, or nil for every screen. A
    /// screen added while another is in view, on the iPhone Duo's two halves
    /// (#168), plays it alone.
    @State private var operatorIntroScreenID: UUID?
    @State private var previousScreenCount: Int = 1
    @State private var keypadResizeGestureStartMultiplier: Double = 1.0
    @State private var isResizingKeypadHeight: Bool = false
    // The height the keypad multiplier is relative to, captured while laying out
    // the resize handle so a keyboard step can be expressed in points. Zero in
    // landscape, where the keypad is pinned and there is nothing to resize.
    @State private var lastKeypadResizeReferenceHeight: CGFloat = 0
    @State private var historyOverlayResizeGestureStartHeight: CGFloat = 0
    @State private var isResizingHistoryOverlay: Bool = false
    @State private var liveHistoryOverlayHeight: CGFloat? = nil
    @State private var liveHistoryOverlayScreenID: UUID? = nil
    @State private var historyClearFeedbackVersionByScreen: [UUID: Int] = [:]
    @State private var operationTextHeightByScreen: [UUID: CGFloat] = [:]
    @State private var portraitDisplayStackHeightByScreen: [UUID: CGFloat] = [:]
    @State private var landscapeDisplayScrollResetTriggerByScreen: [UUID: Int] = [:]
    @State private var landscapeDisplayGlobalFrameByScreen: [UUID: CGRect] = [:]
    @AppStorage("settings.theme") private var preferredThemeRaw: String = AppTheme.system.rawValue
    @AppStorage("settings.language") private var preferredLanguage: String = defaultLocalizationSelectionCode
    @AppStorage("settings.numberFormat.scientific") private var preferredScientificNotation: Bool = true
    @AppStorage("settings.numberFormat.style") private var preferredNumberFormatRaw: String = NumberFormatStyle.detected().rawValue
    @AppStorage("settings.rounding.disableSwipeDown") private var preferredDisablesSwipeDownToRound: Bool = false
    @AppStorage("settings.keypadHeightMultiplier") private var preferredKeypadHeightMultiplier: Double = 1.0
    @AppStorage("settings.reduceMotion.enabled") private var preferredReduceMotionEnabled: Bool = false
    @AppStorage("settings.currency.symbol") private var preferredCurrencySymbol: String = CurrencyCatalog.detected().symbol
    @AppStorage("settings.functionKeys.assignments") private var preferredFunctionKeyAssignmentsRaw: String = ""
    @AppStorage("settings.measure") private var preferredMeasurementSettingsRaw: String = ""

    private var activeScreen: CalculatorScreenSession {
        if focusedHalf == .left, showsSecondaryCalculator, let screen = screenStore.secondaryScreen {
            return screen
        }
        return screenStore.activeScreen
    }

    /// The iPhone Duo in book position with a screen open on the left half
    /// (#168).
    private var showsSecondaryCalculator: Bool {
        screenStore.secondaryIndex != nil && (foldPosture == .book || layoutSupportsTwoCalculators)
    }

    /// Settings opens as a card over a calculator rather than a sheet: on the
    /// Duo's inner display, and wherever two calculators show (#168, #172).
    private var showsCardSettings: Bool {
        foldPosture == .book || showsSecondaryCalculator
    }

    /// The page the focused half is on (#168).
    private var focusedScreenIndex: Int {
        if focusedHalf == .left, showsSecondaryCalculator, let index = screenStore.secondaryIndex {
            return index
        }
        return screenStore.activeIndex
    }

    private var focusedPagingHalf: DuoHalf {
        focusedHalf == .left && showsSecondaryCalculator ? .left : .right
    }

    private var viewModel: CalculatorViewModel {
        activeScreen.viewModel
    }

    private var activeTheme: AppTheme {
        AppTheme(rawValue: activeScreen.settings.themeRawValue) ?? .system
    }

    /// The theme the window takes: the status bar's time and ring sit in the
    /// right calculator's strip, so with two calculators side by side they
    /// follow its theme, not the selected one's (#168).
    private var windowTheme: AppTheme {
        guard showsSecondaryCalculator else { return activeTheme }
        // The iPad's time, date and app name sit at the left of its status
        // bar, over the left calculator; iPadOS colours the bar as a whole,
        // so the small icons at the right go with it (#172).
        if foldPosture != .book, let leftScreen = screenStore.secondaryScreen {
            return theme(for: leftScreen)
        }
        return theme(for: screenStore.activeScreen)
    }

    private var storedHomeScreenSettings: CalculatorScreenSettings {
        let keypadHeightMultiplier = min(max(preferredKeypadHeightMultiplier, 0.5), 1.0)
        return CalculatorScreenSettings(
            themeRawValue: preferredThemeRaw,
            languageCode: preferredLanguage,
            usesScientificNotation: preferredScientificNotation,
            numberFormatStyleRawValue: preferredNumberFormatRaw,
            disablesSwipeDownToRound: preferredDisablesSwipeDownToRound,
            disablesButtonSound: false,
            keypadHeightMultiplier: keypadHeightMultiplier,
            currencySymbol: preferredCurrencySymbol,
            functionKeyAssignments: CalculatorFunctionKeyAssignments(serialized: preferredFunctionKeyAssignmentsRaw),
            measurementSettings: preferredMeasurementSettingsRaw
        )
    }

    private var equalsButtonTitle: String {
        equalsButtonTitle(for: activeScreen)
    }

    /// In the screen's own language, so two calculators side by side can
    /// differ (#168).
    private func equalsButtonTitle(for screen: CalculatorScreenSession) -> String {
        EqualsKeyLabel.usesEnterWord(
            resolvedLocalizationCode: resolvedLocalizationCode(for: screen.settings.languageCode)
        ) ? localizer(for: screen)("key.enter") : EqualsKeyLabel.symbol
    }

    private var clearButtonTitle: String {
        clearButtonTitle(for: activeScreen)
    }

    private func clearButtonTitle(for screen: CalculatorScreenSession) -> String {
        screen.viewModel.shouldShowAllClearButton ? "AC" : "C"
    }

    /// The selected calculator's palette: with two side by side the window's
    /// scheme follows one of them, and a pane over the other must not (#172).
    private var palette: Palette {
        palette(for: activeScreen)
    }

    /// Each screen draws in its own theme and language, so two calculators
    /// side by side on the iPhone Duo can differ (#168). The calculator
    /// subtree shadows `palette` and `localized` with these.
    private func theme(for screen: CalculatorScreenSession) -> AppTheme {
        AppTheme(rawValue: screen.settings.themeRawValue) ?? .system
    }

    private func palette(for screen: CalculatorScreenSession) -> Palette {
        theme(for: screen).palette(using: baseColorScheme, increasedContrast: colorSchemeContrast == .increased)
    }

    /// What a screen on the system theme follows. The window's scheme follows
    /// the focused screen's theme, so with two calculators side by side it
    /// would drag a system-themed one along (#168): the device's appearance
    /// is used instead.
    private var baseColorScheme: ColorScheme {
        guard showsSecondaryCalculator else { return colorScheme }
#if canImport(UIKit)
        return UIScreen.main.traitCollection.userInterfaceStyle == .dark ? .dark : .light
#else
        return colorScheme
#endif
    }

    /// Whether a screen draws dark, for the shading that is not in the palette.
    private func isDarkScheme(for screen: CalculatorScreenSession) -> Bool {
        (theme(for: screen).preferredColorScheme ?? baseColorScheme) == .dark
    }

    private func localizer(for screen: CalculatorScreenSession) -> (String) -> String {
        let code = screen.settings.languageCode
        return { EnterCalcCore.localized($0, languageCode: code) }
    }

    /// With two calculators side by side, the one typed keys do not go to (#168).
    private func isInactiveCalculator(_ half: DuoHalf?) -> Bool {
        guard let half, showsSecondaryCalculator else { return false }
        return focusedHalf != half
    }

    private var actionContext: CalculatorActionContext {
        CalculatorActionContext(
            copy: { copyCurrentResultToPasteboard(from: viewModel) },
            copyOperation: { copyCurrentOperationToPasteboard(from: viewModel) },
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
            toggleHistoryPanel: currentDeviceFamily() == .pad ? { toggleOverlay(.history) } : nil,
            toggleRoundingPanel: currentDeviceFamily() == .pad ? { toggleOverlay(.rounding) } : nil,
            growDisplayArea: { adjustDisplayHeightFromKeyboard(byPoints: Self.keyboardDisplayResizeStep) },
            shrinkDisplayArea: { adjustDisplayHeightFromKeyboard(byPoints: -Self.keyboardDisplayResizeStep) },
            goToNextScreen: { goToNextScreenFromKeyboard() },
            goToPreviousScreen: { goToPreviousScreenFromKeyboard() },
            // Off while Settings is open, like the key capture: the card's
            // drafts belong to the calculator it opened over.
            selectLeftCalculator: showsSecondaryCalculator && !showSettingsSheet ? { selectCalculatorHalf(.left) } : nil,
            selectRightCalculator: showsSecondaryCalculator && !showSettingsSheet ? { selectCalculatorHalf(.right) } : nil,
            currentMode: CalculatorMode.current(for: viewModel),
            selectMode: { selectMode($0, on: activeScreen) }
        )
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
            decimalSeparator: activeScreen.viewModel.numberFormatStyle.decimalSeparator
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

    private var reduceMotionEnabled: Bool {
        systemReduceMotionEnabled || preferredReduceMotionEnabled
    }

    /// Determines if page switching gestures should be disabled.
    /// Disables paging while height adjustments are active to prevent
    /// accidental page switches from incidental horizontal movement during
    /// display area or history overlay resize operations.
    private var isInteractionDisabled: Bool {
        isResizingKeypadHeight || liveHistoryOverlayHeight != nil
    }

    /// Long enough to read as a crossfade, short enough not to hold up the
    /// page change itself.
    static let themeTransitionDuration: Double = 0.28

    private func basicRows(for screen: CalculatorScreenSession) -> [[IOSCalcButton]] {
        [
            [
                .function(clearButtonTitle(for: screen), action: { $0.clearEntry() }),
                configurableKeypadButton(for: .parenthesesKey, screen: screen),
                configurableKeypadButton(for: .percentKey, screen: screen),
                .operation("÷", action: { $0.setOperator(.divide) })
            ],
            [
                .digit("7"), .digit("8"), .digit("9"), .operation("×", action: { $0.setOperator(.multiply) })
            ],
            [
                .digit("4"), .digit("5"), .digit("6"), .operation("−", action: { $0.setOperator(.subtract) })
            ],
            [
                .digit("1"), .digit("2"), .digit("3"), .operation("+", action: { $0.setOperator(.add) })
            ],
            [
                .decimal(),
                .digit("0"),
                .equals(title: equalsButtonTitle(for: screen), columnSpan: 2)
            ]
        ]
    }

    // MARK: - Configurable function keys (#67)

    /// Which functions the page currently shows. Per page, so two pages can be
    /// set up for different work.
    func functionKeyAssignments(for screen: CalculatorScreenSession) -> CalculatorFunctionKeyAssignments {
        screen.settings.functionKeyAssignments
    }

    /// The active page's layout, for the chooser overlay — which only ever
    /// belongs to the page the user is interacting with.
    var functionKeyAssignments: CalculatorFunctionKeyAssignments {
        functionKeyAssignments(for: activeScreen)
    }

    func functionKeyLabel(_ function: CalculatorFunctionKey) -> String {
        localized(function.accessibilityLabelKey)
    }

    /// A mode's key is lit while its mode is on: the currency key in Currency
    /// mode, the tape measure in Measure mode (#139).
    func isModeKeyLit(_ function: CalculatorFunctionKey, on screen: CalculatorScreenSession) -> Bool {
        switch function {
        case .currency: return screen.viewModel.activeCurrencySymbol != nil
        case .measurement: return screen.viewModel.isMeasurementMode
        default: return false
        }
    }

    func performFunction(_ function: CalculatorFunctionKey, on screen: CalculatorScreenSession) {
        ReviewPromptIdleWait.shared.noteInput()
        switch function {
        case .undo: screen.viewModel.undo()
        case .redo: screen.viewModel.redo()
        case .toggleSign: screen.viewModel.toggleSign()
        case .currency: screen.viewModel.toggleCurrencySymbol(screen.settings.currencySymbol)
        case .rounding: toggleOverlay(.rounding)
        case .backspace: screen.viewModel.backspace()
        case .squareRoot: screen.viewModel.squareRoot()
        case .square: screen.viewModel.square()
        case .cube: screen.viewModel.cube()
        case .cubeRoot: screen.viewModel.cubeRoot()
        case .reciprocal: screen.viewModel.reciprocal()
        case .parentheses: screen.viewModel.inputParentheses()
        case .percent: screen.viewModel.applyPercent()
        case .measurement:
            withAnimation(ModeControlsTransition.animation) {
                screen.viewModel.toggleMeasurementMode()
            }
        case .unitMillimetre, .unitCentimetre, .unitMetre, .unitKilometre,
             .unitInch, .unitFoot, .unitYard, .unitMile:
            if let unit = function.lengthUnit {
                screen.viewModel.inputMeasurementUnit(unit)
            }
        }

        // Rounding opens a pane, which VoiceOver moves into; everything else
        // changes the display silently, so say what it shows now (#145).
        if function != .rounding {
            announceForVoiceOver(DisplaySpeech.actionAnnouncement(
                functionKeyLabel(function),
                state: screen.viewModel.displaySpeechState,
                localize: localized
            ))
        }
    }

    private func configurableKeypadButton(for slot: CalculatorFunctionSlot, screen: CalculatorScreenSession) -> IOSCalcButton {
        let function = functionKeyAssignments(for: screen)[slot]
        return .configurable(
            slot: slot,
            function: function,
            currencySymbol: screen.settings.currencySymbol,
            accessibilityLabel: functionKeyLabel(function)
        )
    }

    func openFunctionChooser(for slot: CalculatorFunctionSlot, anchor: CGRect, dragging: Bool) {
        DebugLog.emit("functionKeys", "chooser opened for \(slot.rawValue)")
        animateIfAllowed(.easeOut(duration: 0.14)) {
            functionChooser = FunctionKeyChooserSession(
                slot: slot,
                anchor: anchor,
                dragLocation: dragging ? CGPoint(x: anchor.midX, y: anchor.midY) : nil
            )
        }
        triggerActionFeedback()
    }

    func updateFunctionChooserDrag(_ location: CGPoint) {
        guard functionChooser != nil else { return }
        functionChooser?.dragLocation = location
    }

    func highlightFunctionChooserOption(_ function: CalculatorFunctionKey?) {
        guard functionChooser?.highlighted != function else { return }
        functionChooser?.highlighted = function
        if function != nil { triggerActionFeedback() }
    }

    /// Lifting a finger that is already over an option commits it. Lifting
    /// anywhere else leaves the chooser on screen so the option can be tapped
    /// instead — the hold does not have to become a drag.
    func releaseFunctionChooser() {
        guard let session = functionChooser else { return }
        if let function = session.highlighted {
            commitFunctionChooser(function)
            return
        }

        // No longer a drag, so the panel stops tracking a finger and waits.
        functionChooser?.dragLocation = nil
        functionChooser?.highlighted = nil
    }

    func moveFunctionChooserHighlight(by offset: Int) {
        guard let session = functionChooser,
              let next = session.highlight(movedBy: offset, assignments: functionKeyAssignments) else { return }
        highlightFunctionChooserOption(next)
        VoiceOver.announce(session.spokenOption(
            next,
            assignments: functionKeyAssignments,
            label: { functionKeyLabel($0) },
            localize: localized
        ))
    }

    func commitFunctionChooser(_ function: CalculatorFunctionKey) {
        guard let session = functionChooser else { return }
        updateActiveScreenSettings { $0.functionKeyAssignments.assign(function, to: session.slot) }
        VoiceOver.announce(String(format: localized("a11y.selected"), functionKeyLabel(function)))
        // The choice says it all; no "Edit Action closed" after it.
        VoiceOver.suppressNextPaneClosure()
        triggerActionFeedback(emphasized: true)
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
        updateActiveScreenSettings { $0.functionKeyAssignments = .default }
        DebugLog.emit("functionKeys", "reset; layout = \(describeFunctionKeyLayout())")
        dismissFunctionChooser()
    }

    func dismissFunctionChooser() {
        animateIfAllowed(.easeOut(duration: 0.14)) {
            functionChooser = nil
        }
    }

    @ViewBuilder
    fileprivate func functionChooserOverlay(metrics: IOSLayoutMetrics) -> some View {
        if let session = functionChooser {
            ZStack {
                // Dims the calculator like the rounding, VAT and Tip panes
                // (#131), and a tap on it closes the chooser.
                Color.black.opacity(metrics.mode == .padWide ? 0.22 : 0.4)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { dismissFunctionChooser() }
                    .accessibilityHidden(true)

                CalculatorFunctionKeyChooser(
                    session: session,
                    assignments: functionKeyAssignments,
                    palette: palette,
                    currencySymbol: activeScreen.settings.currencySymbol,
                    title: localized("functionKey.chooser.title"),
                    closeLabel: localized("currency.tool.close"),
                    resetLabels: FunctionKeyResetLabels(
                        button: localized("functionKey.reset"),
                        title: localized("functionKey.reset.title"),
                        message: localized("functionKey.reset.message"),
                        confirm: localized("functionKey.reset.confirm"),
                        cancel: localized("functionKey.reset.cancel")
                    ),
                    isConfirmingReset: Binding(
                        get: { functionChooser?.isConfirmingReset ?? false },
                        set: { functionChooser?.isConfirmingReset = $0 }
                    ),
                    optionHint: localized("a11y.functionKey.hint"),
                    closedAnnouncement: paneClosed("functionKey.chooser.title"),
                    label: { functionKeyLabel($0) },
                    onHighlight: { highlightFunctionChooserOption($0) },
                    onCommit: { commitFunctionChooser($0) },
                    onClose: { dismissFunctionChooser() },
                    onReset: { resetFunctionKeys() }
                )
                // The Duo's fold layouts keep the chooser on the calculator's
                // side of the fold: the focused half in book (#168), the
                // bottom half in top/bottom, which it fits in either way (#132).
                .padding(.leading, foldPaneLeadingInset(metrics: metrics))
                .padding(.trailing, foldPaneTrailingInset(metrics: metrics))
                .padding(.top, metrics.foldPosture == .tabletop ? metrics.foldLayoutY + IOSLayoutMetrics.foldGap / 2 : 0)
            }
            // While the press that opened it is still down, the chooser must
            // not take that touch: appearing under the finger, it left the
            // key's own press gesture unfinished, so the key stayed drawn as
            // pressed and the next tap anywhere was swallowed (#131). The drag
            // is tracked by the key's gesture until the finger lifts.
            .allowsHitTesting(session.dragLocation == nil)
            .transition(.opacity)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let isLandscapePresentation = currentInterfaceOrientationIsLandscape(fallbackSize: geometry.size)
            let screenReferenceSize = currentScreenReferenceSize(fallbackSize: geometry.size)
            let metrics = IOSLayoutMetrics(
                size: geometry.size,
                safeAreaInsets: geometry.safeAreaInsets,
                horizontalSizeClass: horizontalSizeClass,
                deviceFamily: currentDeviceFamily(),
                isLandscapePresentation: isLandscapePresentation,
                screenReferenceSize: screenReferenceSize,
                showsTwoCalculators: screenStore.secondaryIndex != nil
            )

            ZStack(alignment: .top) {
                // Two calculators side by side each bring their own theme,
                // split at the fold (#168).
                if showsSecondaryCalculator, let leftScreen = screenStore.secondaryScreen {
                    HStack(spacing: 0) {
                        palette(for: leftScreen).surface
                            .frame(width: metrics.sideBySideDividerX)
                        // The right calculator's colour runs on under the
                        // rail's strip whichever half is selected.
                        palette(for: screenStore.activeScreen).surface
                    }
                    .ignoresSafeArea()
                    .rotationEffect(.degrees(counterRotatesForUpsideDownPortrait ? 180 : 0))
                } else {
                    palette.surface
                        .ignoresSafeArea()
                }

                layoutBody(metrics: metrics)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    // Positions in the layout, for lining up with the Duo's
                    // fold (#132).
                    .coordinateSpace(.named(Self.layoutCoordinateSpace))
                    .rotationEffect(.degrees(counterRotatesForUpsideDownPortrait ? 180 : 0))
                    // Under a pane's dimmed background nothing can be pressed,
                    // so it leaves the keyboard's Tab order and VoiceOver
                    // (#145). Docked panes (iPad history) dim nothing and
                    // leave the calculator alone.
                    .disabled(isCalculatorCovered(metrics: metrics))
                    .accessibilityHidden(isCalculatorCovered(metrics: metrics))
                    // Audit only, see `auditHidesCalculatorUnderSettingsSheet`.
                    // The sheet binding is false for the in-layout card.
                    .opacity(Self.auditHidesCalculatorUnderSettingsSheet && settingsSheetBinding.wrappedValue ? 0 : 1)
                    // Folding or unfolding the Duo need not turn the device,
                    // so no orientation event follows it (#132).
                    .onChange(of: metrics.foldPosture) { _, _ in
                        syncPhoneUpsideDownPresentation()
                    }
                    // Actions outside the layout need the posture too, and
                    // the left half's calculator only shows in book (#168).
                    .onChange(of: metrics.foldPosture, initial: true) { _, posture in
                        foldPosture = posture
                        if posture != .book {
                            focusedHalf = .right
                        } else {
                            restoreSettingsAfterUnfolding()
                        }
                    }
                    // The iPad: two calculators need the landscape layout
                    // and the room; turned to portrait or narrowed below
                    // it, the second calculator closes and its screen stays
                    // in the pages (#172). The Duo keeps its second
                    // calculator through a fold.
                    .onChange(of: metrics.supportsTwoCalculators, initial: true) { _, supports in
                        layoutSupportsTwoCalculators = supports
                        if !supports, metrics.isPadWindow, screenStore.secondaryIndex != nil {
                            screenStore.closeSecondary()
                            focusedHalf = .right
                        }
                    }

                if showsOverlayScrim(metrics: metrics) {
                    overlayScrim(metrics: metrics)
                }

                overlayPanels(metrics: metrics, containerSize: geometry.size, safeAreaInsets: geometry.safeAreaInsets)
                    .rotationEffect(.degrees(counterRotatesForUpsideDownPortrait ? 180 : 0))

                functionChooserOverlay(metrics: metrics)
                    .rotationEffect(.degrees(counterRotatesForUpsideDownPortrait ? 180 : 0))
                    .zIndex(3)

                if showCopyToast && !(metrics.mode == .phonePortrait && counterRotatesForUpsideDownPortrait) {
                    copyToastOverlay(metrics: metrics, safeAreaInsets: geometry.safeAreaInsets)
                        .rotationEffect(.degrees(counterRotatesForUpsideDownPortrait ? 180 : 0))
                        .transition(.opacity)
                        .zIndex(2)
                }

                IOSHardwareKeyCaptureView(
                    // A rate being typed needs the keyboard focus for its text
                    // field (#124), so the calculator's key capture steps aside.
                    isEnabled: scenePhase == .active && !showSettingsSheet && !rateEditor.isEditing,
                    onKeyPress: handleHardwareKeyAndAnnounce
                )
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // Pages can carry different themes, and switching between a dark
            // one and a light one used to be a hard cut (#83). Animating on the
            // resolved theme lets every colour-driven modifier below crossfade
            // instead — background, keys and text together, rather than the
            // background alone, which would look worse than the hard cut.
            .animation(reduceMotionEnabled ? nil : .easeInOut(duration: Self.themeTransitionDuration), value: activeTheme)
            .preferredColorScheme(windowTheme.preferredColorScheme)
            .focusedSceneValue(\.calculatorActions, actionContext)
            .transaction { transaction in
                if reduceMotionEnabled {
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
            }
            .onAppear {
                syncSystemSettingsMetadata()
                ReviewPromptTracker.shared.recordUse()
                normalizePreferredLanguageIfNeeded()
                syncHomeScreenFromStoredSettings()
                applyActiveScreenConfiguration()
                prepareActionFeedbackGenerators()
                startDeviceOrientationObservation()
                syncPhoneUpsideDownPresentation(atLaunch: true)
                startDisplayShimmerParallaxMotion()
                startOperatorIntroAnimation()
            }
            .onDisappear {
                stopDisplayShimmerParallaxMotion()
                stopDeviceOrientationObservation()
            }
            // Leaving currency mode takes its tools with it, so a panel is
            // never left open over a calculator that is no longer in the mode.
            .onValueChange(of: activeScreen.viewModel.activeCurrencySymbol) { _ in
                dismissCurrencyToolsIfNeeded()
            }
            .onValueChange(of: activeScreen.viewModel.isMeasurementMode) { _ in
                dismissCurrencyToolsIfNeeded()
            }
            // Opening Settings or a pane, or switching page, ends a pending
            // review wait for good, even if the person comes straight back.
            .onValueChange(of: reviewPromptInterruptionKey) { _ in
                ReviewPromptIdleWait.shared.cancel()
            }
            // Every change to the calculator, whatever made it (keypad,
            // hardware keyboard, menu commands, function keys, undo), goes
            // through the review gate: a finished calculation starts the wait,
            // anything else ends it.
            //
            // This view does not redraw for calculator changes (the display
            // and keys observe the page themselves), so it listens for the
            // change notification and looks one turn later, once the change
            // has been made.
            .onReceive(activeScreen.viewModel.objectWillChange) { _ in
                let screen = activeScreen
                DispatchQueue.main.async {
                    requestReviewIfEarned(for: screen)
                }
            }
            .onValueChange(of: scenePhase) { newPhase in
                guard newPhase == .active else {
                    ReviewPromptIdleWait.shared.cancel()
                    if newPhase == .background {
                        ReviewPromptTracker.shared.recordLeaving()
                    }
                    stopDisplayShimmerParallaxMotion()
                    return
                }

                syncSystemSettingsMetadata()
                ReviewPromptTracker.shared.recordUse()
                // The haptics preference lives in the Settings bundle, so it is
                // changed by the Settings app rather than in this process and no
                // change notification arrives. Re-read it on the way back in.
                IOSHapticsPreference.shared.refresh()
                if isDefaultLocalizationSelection(activeScreen.settings.languageCode) {
                    applyActiveScreenConfiguration()
                }
                prepareActionFeedbackGenerators()
                startDisplayShimmerParallaxMotion()
                startOperatorIntroAnimation()
            }
            .onValueChange(of: screenStore.screenCount) { newCount in
                defer { previousScreenCount = newCount }
                guard newCount > previousScreenCount else { return }
                let newScreen = foldPosture == .book ? screenStore.secondaryScreen : screenStore.activeScreen
                startOperatorIntroAnimation(for: newScreen?.id)
            }
            // Swiping to, adding or closing a screen says which screen is now
            // showing and its value (#145): "Screen 2, $1.55 shown".
            .onValueChange(of: screenStore.activeIndex) { index in
                announceScreen(number: index + 1, half: .right)
            }
            .onValueChange(of: screenStore.secondaryIndex) { index in
                if let index {
                    announceScreen(number: index + 1, half: .left)
                } else {
                    focusedHalf = .right
                }
            }
            .onValueChange(of: focusedHalf) { _ in
                applyActiveScreenConfiguration()
            }
            .onValueChange(of: preferredThemeRaw) { _ in
                syncHomeScreenFromStoredSettings()
            }
            .onValueChange(of: preferredLanguage) { newValue in
                syncHomeScreenFromStoredSettings()
                if activeScreen.isHomeScreen {
                    applyLanguage(newValue, refreshing: screenStore.homeScreen.viewModel)
                }
            }
            .onValueChange(of: preferredScientificNotation) { _ in
                syncHomeScreenFromStoredSettings()
            }
            // An open rate edit belongs to the panel; closing the panel by any
            // route (✕, trash, the scrim, leaving Currency mode) abandons it.
            // Any overlay change cancels it, including switching straight
            // between VAT and Tip, which share the editor.
            .onValueChange(of: activeOverlay) { _ in
                rateEditor.cancel()
            }
            // A preset opened for editing by press-and-hold gets the same
            // haptic as the other long-press actions, such as the function-key
            // chooser (#124).
            .onValueChange(of: rateEditor.target) { target in
                if case .preset = target {
                    triggerActionFeedback()
                }
            }
            .onValueChange(of: preferredNumberFormatRaw) { _ in
                syncHomeScreenFromStoredSettings()
            }
            .onValueChange(of: showSettingsSheet) { isPresented in
                if isPresented {
                    stopDisplayShimmerParallaxMotion()
                } else {
                    startDisplayShimmerParallaxMotion()
                }
            }
            .onValueChange(of: preferredReduceMotionEnabled) { _ in
                if reduceMotionEnabled {
                    stopDisplayShimmerParallaxMotion()
                } else {
                    startDisplayShimmerParallaxMotion()
                    startOperatorIntroAnimation()
                }
            }
            .onValueChange(of: systemReduceMotionEnabled) { _ in
                if reduceMotionEnabled {
                    stopDisplayShimmerParallaxMotion()
                } else {
                    startDisplayShimmerParallaxMotion()
                    startOperatorIntroAnimation()
                }
            }
            .onValueChange(of: activeOverlay == .history && !metrics.usesOverlayHistory) { shouldClearHiddenHistoryOverlay in
                guard shouldClearHiddenHistoryOverlay else { return }
                activeOverlay = nil
                resetHistoryOverlayResizeState()
            }
            // With two calculators on the Duo the settings show as a card over
            // that half instead (#168), see `duoSettingsPanel`.
            .sheet(isPresented: settingsSheetBinding) {
                // The cover shows the right calculator, so its sheet is that
                // screen's whichever half was selected before folding (#168).
                settingsSheetContent(for: screenStore.activeScreen, asCard: false)
            }
            .onIOSDeviceOrientationChange {
                isResizingKeypadHeight = false
                resetHistoryOverlayResizeState()
                syncPhoneUpsideDownPresentation()
                updateDisplayShimmerParallax()
                reconcileDisplayLayoutAfterOrientationChange()
            }
        }
        // The only keyboard this screen raises is the rate alert's (#124), and
        // nothing here needs to stay above it. Without this the layout measured
        // a screen shortened by the keyboard and lifted the VAT/Tip panel over
        // the calculator; now the keyboard simply covers the bottom.
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }
}

private extension EnterCalcIOSView {
    /// The centred sheet, everywhere but the Duo's inner display in book
    /// position, where Settings is a card over the calculator instead. The
    /// sheet also goes when the Duo opens into that position, and that
    /// dismissal must not close Settings: the card takes over on the right
    /// calculator, so the open cover and the inner display match (#168).
    var settingsSheetBinding: Binding<Bool> {
        Binding(
            get: { showSettingsSheet && !showsCardSettings },
            set: {
                if !$0, !showsCardSettings {
                    settingsSheetDismissedAt = Date()
                    showSettingsSheet = false
                }
            }
        )
    }

    /// The Duo opening dismisses the cover's sheet before the layout learns
    /// of the new posture; a dismissal moments before the posture turns to
    /// book was that, and Settings opens again as the card (#168).
    func restoreSettingsAfterUnfolding() {
        guard !showSettingsSheet, Date().timeIntervalSince(settingsSheetDismissedAt) < 1.5 else { return }
        settingsSheetDismissedAt = .distantPast
        // The cover's sheet was the right calculator's, so the card is too.
        focusedHalf = .right
        showSettingsSheet = true
    }

    /// Book: the focused half's settings show as a card over that half, so
    /// the rest stays in view (#168); on the right alone when it is the only
    /// calculator.
    var showsDuoSettings: Bool {
        showSettingsSheet && showsCardSettings
    }

    /// The Duo's card appears in place, with no animation (#168).
    func openSettings() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            showSettingsSheet = true
        }
    }

    func closeSettings() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            showSettingsSheet = false
        }
    }

    /// Settings for one screen. The bindings hold that screen, not whichever
    /// is selected when a draft is committed: folding the Duo with the left
    /// card open selects the right calculator, and the outgoing card's
    /// drafts must still land on the left one (#168).
    func settingsSheetContent(for screen: CalculatorScreenSession, asCard: Bool) -> some View {
        IOSSettingsSheet(
            titleKey: settingsTitleKey(for: screen),
            appearanceLabelKey: appearanceLabelKey(for: screen),
            selectedTheme: themeBinding(for: screen),
            selectedLanguage: languageBinding(for: screen),
            usesScientificNotation: scientificNotationBinding(for: screen),
            selectedNumberFormat: numberFormatBinding(for: screen),
            selectedCurrencySymbol: currencySymbolBinding(for: screen),
            disablesSwipeDownToRound: disableSwipeDownToRoundBinding(for: screen),
            availableLanguages: availableLanguageOptions(),
            // The card sits in the layout, which is already turned.
            counterRotatesForUpsideDownPortrait: !asCard && counterRotatesForUpsideDownPortrait,
            // Closing here is the user's doing, so it is not recorded as a
            // dismissal the Duo's unfolding may have caused.
            onClose: { closeSettings() }
        )
        // A sheet takes its text size from the window, not the root
        // view's environment, so the Text Size setting is applied here too.
        .appTextSize()
    }

    /// Book with two calculators (#168): Settings over the focused
    /// calculator's display and keys, under its header, dimming the rest
    /// like the other panes.
    @ViewBuilder
    func duoSettingsPanel(metrics: IOSLayoutMetrics, containerSize: CGSize) -> some View {
        let leadingInset = focusedHalf == .left ? metrics.sideBySideLeftCalculatorMinX : metrics.sideBySideRightCalculatorMinX
        // Under the header, or from the display's top where a rail has
        // taken the header's row.
        let hasRail = metrics.usesTrailingRail || metrics.mode == .padWide
        let topInset = metrics.topPadding + (hasRail ? metrics.contentTopPadding : metrics.headerHeight)
        let shape = RoundedRectangle(cornerRadius: metrics.surfaceCornerRadius, style: .continuous)
        settingsSheetContent(for: activeScreen, asCard: true)
            .frame(width: metrics.sideBySideCalculatorWidth, height: max(0, containerSize.height - topInset - metrics.bottomPadding))
            .clipShape(shape)
            .shadow(color: Color.black.opacity(0.3), radius: 16, y: 8)
            .padding(.leading, leadingInset)
            .padding(.top, topInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityPane(
                title: localized(settingsTitleKey(for: activeScreen)),
                closedAnnouncement: paneClosed(settingsTitleKey(for: activeScreen)),
                onClose: { closeSettings() }
            )
    }

    func themeBinding(for screen: CalculatorScreenSession) -> Binding<String> {
        Binding(
            get: { screen.settings.themeRawValue },
            set: { newValue in
                updateSettings(of: screen) { $0.themeRawValue = newValue }
            }
        )
    }

    func languageBinding(for screen: CalculatorScreenSession) -> Binding<String> {
        Binding(
            get: { screen.settings.languageCode },
            set: { newValue in
                updateSettings(of: screen) { $0.languageCode = newValue }
                applyLanguage(newValue, refreshing: screen.viewModel)
            }
        )
    }

    func scientificNotationBinding(for screen: CalculatorScreenSession) -> Binding<Bool> {
        Binding(
            get: { screen.settings.usesScientificNotation },
            set: { newValue in
                updateSettings(of: screen) { $0.usesScientificNotation = newValue }
            }
        )
    }

    func numberFormatBinding(for screen: CalculatorScreenSession) -> Binding<String> {
        Binding(
            get: { screen.settings.numberFormatStyleRawValue },
            set: { newValue in
                updateSettings(of: screen) { $0.numberFormatStyleRawValue = newValue }
            }
        )
    }

    func currencySymbolBinding(for screen: CalculatorScreenSession) -> Binding<String> {
        Binding(
            get: { screen.settings.currencySymbol },
            set: { newValue in
                updateSettings(of: screen) { $0.currencySymbol = newValue }
                // Re-label a value already on screen so the change is visible
                // immediately rather than only on the next entry.
                if screen.viewModel.activeCurrencySymbol != nil {
                    screen.viewModel.inputCurrencySymbol(newValue)
                }
            }
        )
    }

    func disableSwipeDownToRoundBinding(for screen: CalculatorScreenSession) -> Binding<Bool> {
        Binding(
            get: { screen.settings.disablesSwipeDownToRound },
            set: { newValue in
                updateSettings(of: screen) { $0.disablesSwipeDownToRound = newValue }
            }
        )
    }

    func settingsTitleKey(for screen: CalculatorScreenSession) -> String {
        screen.isHomeScreen ? "settings.title" : "settings.screen.title"
    }

    func appearanceLabelKey(for screen: CalculatorScreenSession) -> String {
        screen.isHomeScreen ? "settings.appearance.label" : "settings.appearance.screenLabel"
    }

    /// Book on the iPhone Duo (#168): the right half's button always opens a
    /// new screen, which appears on the left half, and the left half's always
    /// closes the screen it shows. Elsewhere the home screen's button opens
    /// and every other screen's closes.
    func pageActionOpensScreen(for screen: CalculatorScreenSession, half: DuoHalf?) -> Bool {
        switch half {
        case .left: return false
        case .right: return true
        case nil: return screen.isHomeScreen
        }
    }

    func pageActionLabelKey(for screen: CalculatorScreenSession, half: DuoHalf? = nil) -> String {
        pageActionOpensScreen(for: screen, half: half) ? "screen.new" : "screen.close"
    }

    func pageActionImageName(for screen: CalculatorScreenSession, half: DuoHalf? = nil) -> String {
        pageActionOpensScreen(for: screen, half: half) ? "plus.square.on.square" : "xmark.square"
    }

    /// A hardware key, then any result, error or "Cleared" it caused, as the
    /// keypad announces them (#145). Return after 5 + 7 says "Equals 12".
    func handleHardwareKeyAndAnnounce(_ event: IOSHardwareKeyEvent) -> Bool {
        let screen = activeScreen
        let before = screen.viewModel.displaySpeechState
        let handled = handleHardwareKey(event)
        if handled {
            announceDisplayChange(from: before, on: screen)
        }
        return handled
    }

    func handleHardwareKey(_ event: IOSHardwareKeyEvent) -> Bool {
        // Tab moves keyboard focus between controls (Full Keyboard Access),
        // in a pane or on the calculator, so it is never used here (#145).
        if event.keyCode == .keyboardTab {
            return false
        }

        // With a pane open, Space presses whichever of its controls has
        // keyboard focus, so it must not reach the pane's own key handling.
        if event.keyCode == .keyboardSpacebar,
           activeOverlay != nil || functionChooser != nil {
            return false
        }

        ReviewPromptIdleWait.shared.noteInput()

        // The function-key chooser is in front: Escape closes it, and no key
        // reaches the calculator behind it.
        if let session = functionChooser {
            // The reset confirmation takes its own keys.
            if session.isConfirmingReset { return false }
            switch event.keyCode {
            // Delete presses the trash, which asks before resetting (#145).
            case .keyboardDeleteOrBackspace, .keyboardDeleteForward:
                functionChooser?.isConfirmingReset = true
                return true
            case .keyboardEscape:
                dismissFunctionChooser()
                return true
            // The arrows move the highlight through the options and Return
            // gives the key the highlighted one (#145).
            case .keyboardLeftArrow: moveFunctionChooserHighlight(by: -1); return true
            case .keyboardRightArrow: moveFunctionChooserHighlight(by: 1); return true
            case .keyboardUpArrow: moveFunctionChooserHighlight(by: -CalculatorFunctionKeyChooser.columns); return true
            case .keyboardDownArrow: moveFunctionChooserHighlight(by: CalculatorFunctionKeyChooser.columns); return true
            case .keyboardReturnOrEnter, .keypadEnter:
                if let function = functionChooser?.highlighted {
                    commitFunctionChooser(function)
                }
                return true
            default:
                return false
            }
        }

        // ⌘← and ⌘→ move the keyboard to the left or the right of two
        // calculators side by side, on the iPhone Duo and the iPad (#168,
        // #172). Before the input side effects below: naming the half
        // already selected must leave its pane and scroll alone.
        if event.modifierFlags.contains(.command),
           event.keyCode == .keyboardLeftArrow || event.keyCode == .keyboardRightArrow {
            guard showsSecondaryCalculator else { return false }
            selectCalculatorHalf(event.keyCode == .keyboardLeftArrow ? .left : .right)
            return true
        }

        resetLandscapeDisplayScroll(for: activeScreen)

        let hasNoModifiers = event.modifierFlags.intersection([.command, .alternate, .control, .shift]).isEmpty

        // In the Tip pane, ← and → move the rate slider a notch, like they
        // move the rounding slider; the pane says the new amounts.
        if activeOverlay == .tip,
           event.keyCode == .keyboardLeftArrow || event.keyCode == .keyboardRightArrow,
           hasNoModifiers {
            if let next = TipRateStep.next(after: tipRate, up: event.keyCode == .keyboardRightArrow) {
                tipRate = next
                triggerActionFeedback()
            }
            return true
        }

        // Delete presses the pane's trash: VAT or Tip comes off the display
        // and the pane closes (#145).
        if activeOverlay == .vat || activeOverlay == .tip,
           event.keyCode == .keyboardDeleteOrBackspace || event.keyCode == .keyboardDeleteForward,
           hasNoModifiers {
            activeScreen.viewModel.removeLiveToolResult(activeOverlay == .vat ? .vat : .tip)
            dismissActiveOverlay()
            return true
        }

        // VAT and Tip apply live to the display, so any other key on the
        // calculator while one is open — typing, or a shortcut such as ⌘V, ⌘Z
        // or ⌘Delete — closes it first: the result stays, and the key then
        // does what it always does (#124). Escape just closes the pane.
        if activeOverlay == .vat || activeOverlay == .tip {
            closeToolPane()
            if event.keyCode == .keyboardEscape { return true }
        }

        let unsupportedModifiers = event.modifierFlags.intersection([.control])
        guard unsupportedModifiers.isEmpty else {
            DebugLog.emit(
                "KEY",
                "iOS key ignored due to modifiers code:\(event.keyCode?.rawValue.description ?? "nil") modifiers:\(event.modifierFlags.rawValue)"
            )
            return false
        }

        let chars = event.charactersIgnoringModifiers ?? ""
        let inputChars = event.characters ?? chars
        let isCommand = event.modifierFlags.contains(.command)

        if isCommand {
            if event.keyCode == .keyboardDeleteOrBackspace || event.keyCode == .keyboardDeleteForward {
                viewModel.clearAll()
                return true
            }
            switch chars.lowercased() {
            case ",":
                // ⌘, opens Settings, as on the Mac (#164).
                openSettings()
                return true
            case "c":
                // Handled here as well as in the menu, because this capture
                // view sees hardware-keyboard events first — the same reason
                // ⌘C is handled here rather than left to the Copy menu item.
                if event.modifierFlags.contains(.shift) {
                    copyCurrentOperationToPasteboard(from: viewModel)
                } else {
                    copyCurrentResultToPasteboard(from: viewModel)
                }
                return true
            case "v":
                pasteFromPasteboard(into: viewModel)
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

        // Shift + arrows are menu commands (page switching and display
        // resizing). Handled here as well, for the same reason as ⇧⌘C above:
        // otherwise the bare-arrow cases below would take them as a caret move
        // or open the rounding overlay before the menu ever saw them.
        if event.modifierFlags.intersection([.shift, .alternate]) == .shift {
            switch event.keyCode {
            case .keyboardLeftArrow:
                goToPreviousScreenFromKeyboard()
                return true
            case .keyboardRightArrow:
                goToNextScreenFromKeyboard()
                return true
            case .keyboardDownArrow:
                // Down grows the display, as on the Mac (#164).
                adjustDisplayHeightFromKeyboard(byPoints: Self.keyboardDisplayResizeStep)
                return true
            case .keyboardUpArrow:
                adjustDisplayHeightFromKeyboard(byPoints: -Self.keyboardDisplayResizeStep)
                return true
            default:
                break
            }
        }

        if handleHistoryOverlayHardwareKey(event) {
            return true
        }

        if handleRoundingOverlayHardwareKey(event) {
            return true
        }

        let insertFunctionCharacter = Character(UnicodeScalar(0xF727)!)
        let isInsertLikeHIDUsage = event.keyCode.map { code in
            // Apple keyboards can report the physical Insert key as Help (0x75).
            code.rawValue == 0x49 || code.rawValue == 0x75
        } ?? false
        let isInsertKey = isInsertLikeHIDUsage
            || chars.contains(insertFunctionCharacter)
            || inputChars.contains(insertFunctionCharacter)
        DebugLog.emit(
            "KEY",
            "iOS key route code:\(event.keyCode?.rawValue.description ?? "nil") chars:\(debugKeyCharacters(event.charactersIgnoringModifiers)) input:\(debugKeyCharacters(event.characters)) insert:\(isInsertKey) overlay:\(String(describing: activeOverlay)) canEdit:\(viewModel.canDirectlyEditDisplay)"
        )

        // Insert enters direct display editing and places the caret at the trailing boundary.
        if activeOverlay == nil, isInsertKey {
            guard viewModel.canDirectlyEditDisplay else {
                DebugLog.emit("KEY", "iOS insert detected but direct display editing is unavailable")
                return true
            }
            let trailingBoundary = Array(viewModel.display).count
            viewModel.setDisplayEditCursor(displayBoundaryIndex: trailingBoundary)
            DebugLog.emit("KEY", "iOS insert enabled display editing at boundary:\(trailingBoundary)")
            return true
        }

        if isInsertKey {
            DebugLog.emit("KEY", "iOS insert detected but blocked by active overlay:\(String(describing: activeOverlay))")
        }

        switch event.keyCode {
        case .keyboardDownArrow:
            openRoundingOverlayFromKeyboard()
            return true
        case .keyboardLeftArrow:
            if activeOverlay != .rounding {
                return viewModel.moveDisplayEditCursorLeft()
            }
            return adjustRoundingSelectionFromKeyboard(delta: -1)
        case .keyboardRightArrow:
            if activeOverlay != .rounding {
                return viewModel.moveDisplayEditCursorRight()
            }
            return adjustRoundingSelectionFromKeyboard(delta: 1)
        case .keyboardEscape:
            if viewModel.isDirectlyEditingDisplay {
                viewModel.clearDisplayEditCursor()
                return true
            }
            viewModel.clearAll()
            return true
        case .keyboardEnd:
            if viewModel.isDirectlyEditingDisplay {
                viewModel.clearDisplayEditCursor()
                return true
            }
            viewModel.clearAll()
            return true
        case .keyboardDeleteOrBackspace, .keyboardDeleteForward:
            viewModel.backspace()
            return true
        case .keyboardReturnOrEnter, .keypadEnter:
            if viewModel.isDirectlyEditingDisplay {
                viewModel.clearDisplayEditCursor()
                return true
            }
            playEnterButtonSoundIfEnabled()
            viewModel.evaluate()
            return true
        default:
            break
        }

        // Measure mode's own keys come first: `'`, `"`, unit letters, and `/`
        // inside a number (#139).
        if viewModel.handleMeasurementKey(inputChars) {
            return true
        }

        switch inputChars {
        case "(":
            viewModel.inputParenthesis("(")
            return true
        case ")":
            viewModel.inputParenthesis(")")
            return true
        case "0", "1", "2", "3", "4", "5", "6", "7", "8", "9":
            viewModel.inputDigit(inputChars)
            return true
        case "+":
            viewModel.setOperator(.add)
            return true
        case "-":
            viewModel.setOperator(.subtract)
            return true
        case "*", "x", "X":
            viewModel.setOperator(.multiply)
            return true
        case "/":
            viewModel.setOperator(.divide)
            return true
        case ".":
            viewModel.inputDecimal()
            return true
        case "%":
            viewModel.applyPercent()
            return true
        case "$", "€", "£", "¥", "₹", "₩", "₽", "฿", "₺", "₫", "₴", "₪", "₦", "₱", "₲", "₡", "₵", "₭", "₮", "₤", "₳", "₸", "₼", "₾", "₣", "₠", "₧", "₯", "₿":
            viewModel.inputTypedCurrencySymbol(inputChars)
            return true
        case "=":
            playEnterButtonSoundIfEnabled()
            viewModel.evaluate()
            return true
        default:
            break
        }

        return false
    }

    func syncHomeScreenFromStoredSettings() {
        screenStore.syncHomeScreenSettings(storedHomeScreenSettings)
    }

    func startOperatorIntroAnimation(for screenID: UUID? = nil) {
        operatorIntroScreenID = screenID
        guard !reduceMotionEnabled else {
            operatorRevealProgress = 4.0
            operatorAnimFadeOpacity = 0.0
            displayShimmerIntroActive = false
            return
        }

        let revealDuration: Double = 0.46
        let fadeDelay: Double = 0.48
        let fadeDuration: Double = 0.22
        operatorRevealProgress = 0.0
        operatorAnimFadeOpacity = 1.0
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
        startShimmerIntroAnimation()
    }

    func introAnimationApplies(to screen: CalculatorScreenSession) -> Bool {
        operatorIntroScreenID == nil || operatorIntroScreenID == screen.id
    }

    func startShimmerIntroAnimation() {
        guard !reduceMotionEnabled else {
            displayShimmerIntroActive = false
            displayShimmerAngleDegrees = displayShimmerBaseAngle()
            return
        }

        displayShimmerIntroActive = true
        displayShimmerAngleDegrees = 0
        withAnimation(.easeOut(duration: 1.0)) {
            displayShimmerAngleDegrees = -28
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) {
            displayShimmerIntroActive = false
        }
    }

    func updateActiveScreenSettings(_ update: (inout CalculatorScreenSettings) -> Void) {
        updateSettings(of: activeScreen, update)
    }

    func updateSettings(of screen: CalculatorScreenSession, _ update: (inout CalculatorScreenSettings) -> Void) {
        var updated = screen.settings
        update(&updated)

        if screen.isHomeScreen {
            storeHomeScreenSettings(updated)
        } else {
            screen.replaceSettings(updated)
        }
    }

    /// The home screen's settings are the app's stored settings.
    func storeHomeScreenSettings(_ settings: CalculatorScreenSettings) {
        preferredThemeRaw = settings.themeRawValue
        preferredLanguage = settings.languageCode
        preferredScientificNotation = settings.usesScientificNotation
        preferredNumberFormatRaw = settings.numberFormatStyleRawValue
        preferredDisablesSwipeDownToRound = settings.disablesSwipeDownToRound
        preferredKeypadHeightMultiplier = settings.keypadHeightMultiplier
        preferredCurrencySymbol = settings.currencySymbol
        preferredFunctionKeyAssignmentsRaw = settings.functionKeyAssignments.serialized
        preferredMeasurementSettingsRaw = settings.measurementSettings
        screenStore.syncHomeScreenSettings(settings)
    }

    func applyActiveScreenConfiguration() {
        let screen = activeScreen
        screen.applyCalculatorSettings()
        applyLanguage(screen.settings.languageCode, refreshing: screen.viewModel)
    }

    /// Shift + Right. Moving past the last page opens a new one, matching what
    /// swiping in the same direction already does — the shortcut is not a
    /// second, more limited way to get around.
    func goToNextScreenFromKeyboard() {
        guard !isInteractionDisabled else { return }

        let index = focusedScreenIndex
        if index < screenStore.screenCount - 1 {
            navigateToScreen(at: index + 1, half: focusedPagingHalf)
        } else if screenStore.canCreateScreen {
            // Two calculators: the new page belongs to the focused half's
            // pager, as it does when that half swipes past its last page.
            if showsSecondaryCalculator {
                createScreenBySwipe(on: focusedPagingHalf)
            } else {
                createScreenAfterActive()
            }
        }
    }

    /// Shift + Left. There is nothing before the first page, so this stops
    /// rather than wrapping.
    func goToPreviousScreenFromKeyboard() {
        guard !isInteractionDisabled else { return }

        let index = focusedScreenIndex
        guard index > 0 else { return }

        navigateToScreen(at: index - 1, half: focusedPagingHalf)
    }

    func announceScreen(number: Int, half: DuoHalf) {
        guard let screen = half == .left ? screenStore.secondaryScreen : screenStore.activeScreen else { return }
        // Two calculators side by side say which half moved (#168):
        // "Left, Screen 2, 0 shown".
        let namesHalf = showsSecondaryCalculator
        // After the page has moved, so VoiceOver's own page-change speech
        // comes first; skipped if another swipe has moved on since.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            let current = half == .left ? screenStore.secondaryIndex : screenStore.activeIndex
            guard current == number - 1 else { return }
            var announcement = DisplaySpeech.instanceAnnouncement(
                number: number,
                isWindow: false,
                state: screen.viewModel.displaySpeechState,
                localize: localized
            )
            if namesHalf {
                announcement = String(
                    format: localized("a11y.announce.halfScreen"),
                    localized(half == .left ? "a11y.half.left" : "a11y.half.right"),
                    announcement
                )
            }
            VoiceOver.announce(announcement)
        }
    }

    func navigateToScreen(at index: Int, half: DuoHalf = .right) {
        guard screenStore.screens.indices.contains(index) else { return }
        animateIfAllowed(.interactiveSpring(response: 0.28, dampingFraction: 0.88, blendDuration: 0.2)) {
            activeOverlay = nil
            isResizingHistoryOverlay = false
            liveHistoryOverlayHeight = nil
            liveHistoryOverlayScreenID = nil
            if half == .left {
                _ = screenStore.activateSecondaryScreen(at: index)
            } else {
                _ = screenStore.activateScreen(at: index)
            }
        }
        applyActiveScreenConfiguration()
    }

    /// The 1 | 2 toggle: the other calculator takes the keyboard, and VoiceOver hears which
    /// one is active and what it shows (#168).
    func switchCalculatorHalf() {
        selectCalculatorHalf(focusedHalf == .left ? .right : .left)
    }

    /// Makes a half the one typed keys, the panes and Settings go to, and
    /// says so (#168).
    func selectCalculatorHalf(_ half: DuoHalf) {
        guard showsSecondaryCalculator, focusedHalf != half else { return }
        focusedHalf = half
        activeOverlay = nil
        let screen = activeScreen
        let number = focusedScreenIndex + 1
        let shown = DisplaySpeech.instanceAnnouncement(
            number: number,
            isWindow: false,
            state: screen.viewModel.displaySpeechState,
            localize: localized
        )
        VoiceOver.announce(String(
            format: localized("a11y.announce.halfActive"),
            localized(half == .left ? "a11y.half.leftCalculator" : "a11y.half.rightCalculator"),
            shown
        ))
    }

    /// Touching a half makes it the one typed keys, the panes and the
    /// settings sheet go to (#168).
    func focusHalf(_ half: DuoHalf) {
        guard focusedHalf != half, Date() >= focusLockedUntil else { return }
        guard half == .right || showsSecondaryCalculator else { return }
        focusedHalf = half
    }

    /// Book: the rail's dual-mode button opens the left half, on the screen
    /// after the right's (or before it, when the right shows the last), or
    /// on a new screen when there is only one (#168). The left half takes
    /// the typing, as a new screen does.
    func enterDualMode() {
        guard foldPosture == .book || layoutSupportsTwoCalculators, !showsSecondaryCalculator else { return }
        activeOverlay = nil
        if screenStore.screenCount > 1 {
            let active = screenStore.activeIndex
            let index = active + 1 < screenStore.screenCount ? active + 1 : active - 1
            _ = screenStore.showSecondaryScreen(at: index)
        } else {
            guard screenStore.canCreateScreen else { return }
            isResizingHistoryOverlay = false
            liveHistoryOverlayHeight = nil
            liveHistoryOverlayScreenID = nil
            _ = screenStore.insertSecondaryScreenAfterActive(homeSettings: storedHomeScreenSettings)
        }
        focusedHalf = .left
        focusLockedUntil = Date().addingTimeInterval(0.4)
        applyActiveScreenConfiguration()
    }

    func createScreenAfterActive() {
        guard screenStore.canCreateScreen else { return }
        // Book on the iPhone Duo: the new screen opens on the left half, which
        // takes the typing (#168). Nothing slides, so no animation: the
        // right half's pager grows by a page that stays off screen, and the
        // settings button of a page added mid-animation was left with a
        // stale frame (it is UIKit-hosted for its context menu).
        if foldPosture == .book || showsSecondaryCalculator {
            activeOverlay = nil
            isResizingHistoryOverlay = false
            liveHistoryOverlayHeight = nil
            liveHistoryOverlayScreenID = nil
            _ = screenStore.insertSecondaryScreenAfterActive(homeSettings: storedHomeScreenSettings)
            focusedHalf = .left
            focusLockedUntil = Date().addingTimeInterval(0.4)
            applyActiveScreenConfiguration()
            return
        }
        animateIfAllowed(.interactiveSpring(response: 0.28, dampingFraction: 0.88, blendDuration: 0.2)) {
            activeOverlay = nil
            isResizingHistoryOverlay = false
            liveHistoryOverlayHeight = nil
            liveHistoryOverlayScreenID = nil
            _ = screenStore.insertScreenAfterActive(homeSettings: storedHomeScreenSettings)
        }
        applyActiveScreenConfiguration()
    }

    func closeActiveScreen() {
        closeScreen(in: focusedPagingHalf)
    }

    /// Book: a swipe past the last page on a half opens a new screen on that
    /// half, after the screen it showed, and that half takes the typing;
    /// the other half keeps its screen and does not move (#168).
    func createScreenBySwipe(on half: DuoHalf) {
        guard screenStore.canCreateScreen else { return }
        halvesHoldingStill = showsSecondaryCalculator ? [half == .left ? .right : .left] : []
        DispatchQueue.main.async {
            halvesHoldingStill = []
        }
        animateIfAllowed(.interactiveSpring(response: 0.28, dampingFraction: 0.88, blendDuration: 0.2)) {
            activeOverlay = nil
            isResizingHistoryOverlay = false
            liveHistoryOverlayHeight = nil
            liveHistoryOverlayScreenID = nil
            if half == .left, let secondaryIndex = screenStore.secondaryIndex {
                _ = screenStore.insertSecondaryScreen(after: secondaryIndex, homeSettings: storedHomeScreenSettings)
            } else {
                _ = screenStore.insertScreenAfterActive(homeSettings: storedHomeScreenSettings)
            }
        }
        if half == .left, showsSecondaryCalculator {
            focusedHalf = .left
        } else {
            focusedHalf = .right
        }
        focusLockedUntil = Date().addingTimeInterval(0.4)
        applyActiveScreenConfiguration()
    }

    /// Closes the screen a half shows. The home screen closes from the left
    /// half like any other, the next screen becoming the home screen, so
    /// closing from there goes through every screen; with one screen left
    /// the left half goes back to history (#168). On the right it stays.
    func closeScreen(in half: DuoHalf) {
        let index: Int
        if half == .left, showsSecondaryCalculator, let secondaryIndex = screenStore.secondaryIndex {
            index = secondaryIndex
        } else {
            index = screenStore.activeIndex
        }
        let closingScreen = screenStore.screens[index]
        let closingScreenID = closingScreen.id
        // Only a half that showed the closed screen moves; the other keeps
        // its page in view, its index and the page count just renumbered.
        var holdingStill: Set<DuoHalf> = []
        if showsSecondaryCalculator {
            if screenStore.activeScreen !== closingScreen { holdingStill.insert(.right) }
            if screenStore.secondaryScreen !== closingScreen { holdingStill.insert(.left) }
        }
        halvesHoldingStill = holdingStill
        DispatchQueue.main.async {
            halvesHoldingStill = []
        }
        animateIfAllowed(.interactiveSpring(response: 0.28, dampingFraction: 0.88, blendDuration: 0.2)) {
            activeOverlay = nil
            isResizingHistoryOverlay = false
            liveHistoryOverlayHeight = nil
            liveHistoryOverlayScreenID = nil
            if index == 0 {
                if half == .left, screenStore.screenCount > 1,
                   screenStore.closeHomeScreenPromotingNext() {
                    // The new home screen's settings are now the app's.
                    storeHomeScreenSettings(screenStore.homeScreen.settings)
                    historyClearFeedbackVersionByScreen.removeValue(forKey: closingScreenID)
                    operationTextHeightByScreen.removeValue(forKey: closingScreenID)
                    portraitDisplayStackHeightByScreen.removeValue(forKey: closingScreenID)
                } else if half == .left {
                    screenStore.closeSecondary()
                }
            } else if screenStore.closeScreen(at: index) {
                historyClearFeedbackVersionByScreen.removeValue(forKey: closingScreenID)
                operationTextHeightByScreen.removeValue(forKey: closingScreenID)
                portraitDisplayStackHeightByScreen.removeValue(forKey: closingScreenID)
            }
        }
        applyActiveScreenConfiguration()
    }

    func handlePageAction(half: DuoHalf? = nil) {
        switch half {
        case .left:
            closeScreen(in: .left)
        case .right:
            createScreenAfterActive()
        case nil:
            if activeScreen.isHomeScreen {
                createScreenAfterActive()
            } else {
                closeActiveScreen()
            }
        }
    }

    /// Book: the panes and the chooser stay on the focused half (#132, #168).
    func foldPaneLeadingInset(metrics: IOSLayoutMetrics) -> CGFloat {
        guard metrics.foldPosture == .book else { return 0 }
        return focusedHalf == .left && showsSecondaryCalculator ? 0 : metrics.foldCalculatorMinX
    }

    func foldPaneTrailingInset(metrics: IOSLayoutMetrics) -> CGFloat {
        guard metrics.foldPosture == .book, focusedHalf == .left, showsSecondaryCalculator else { return 0 }
        // The left calculator's colour runs up to the divider.
        return metrics.foldRightHalfWidth + metrics.foldCalculatorMinX - metrics.foldDividerX
    }

    /// The iPad in landscape: the side panes keep clear of the rail, and
    /// with two calculators they hang off the focused one's trailing edge
    /// (#172).
    func padPaneTrailingInset(metrics: IOSLayoutMetrics) -> CGFloat {
        guard metrics.mode == .padWide else { return 0 }
        let leftFocused = showsSecondaryCalculator && focusedHalf == .left
        return metrics.padRailWidth + (leftFocused ? metrics.padHalfCalculatorWidth + metrics.padHalfGap : 0)
    }

    /// The overlay panes' text scale (#152): the Text Size setting, or the
    /// system's text size when following it.
    var paneTextScale: CGFloat {
        PaneTextScale.resolved(TextSizePreference(storedValue: storedTextSize), systemScale: paneDynamicTypeScale)
    }

    /// How tall a VAT, Tip or rounding pane may grow before it scrolls: it
    /// keeps clear of the header and the top of the display.
    func paneMaximumHeight(metrics: IOSLayoutMetrics, containerSize: CGSize) -> CGFloat {
        // Tabletop: below the fold only (#132).
        if metrics.foldPosture == .tabletop {
            return metrics.foldBottomHalfHeight
        }
        let fraction: CGFloat = metrics.mode == .phoneLandscape ? 0.85 : 0.7
        return containerSize.height * fraction
    }

    func overlayPanels(metrics: IOSLayoutMetrics, containerSize: CGSize, safeAreaInsets: EdgeInsets) -> some View {
        let paneMaxHeight = paneMaximumHeight(metrics: metrics, containerSize: containerSize)
        // The stack keeps the whole container even with no pane in it.
        // Empty, it had no size and sat at the top centre, and the pane
        // that opened in it rode along as the stack grew to the final
        // frame: a slide in from the side on top of its own slide up (#168).
        return ZStack(alignment: .top) {
            if showsDuoSettings {
                duoSettingsPanel(metrics: metrics, containerSize: containerSize)
            }

            if metrics.usesOverlayHistory, activeOverlay == .history {
                historyOverlayPanel(metrics: metrics, containerHeight: containerSize.height, screen: activeScreen) {
                    IOSHistoryPanel(
                        entries: activeScreen.viewModel.history,
                        palette: palette,
                        metrics: metrics,
                        clearFeedbackVersion: historyClearFeedbackVersion(for: activeScreen),
                        bottomSafeAreaInset: metrics.mode == .phonePortrait ? safeAreaInsets.bottom : 0,
                        isResizing: isResizingHistoryOverlay,
                        onResizeChanged: { value in
                            updateHistoryOverlayHeight(for: activeScreen, metrics: metrics, containerHeight: containerSize.height, dragValue: value)
                        },
                        onResizeEnded: {
                            finishHistoryOverlayResize(for: activeScreen, metrics: metrics, containerHeight: containerSize.height)
                        },
                        onSelect: { entry in
                            activeScreen.viewModel.reuse(entry)
                            dismissHistoryOverlay()
                        },
                        onClear: {
                            triggerHistoryClearFeedback(for: activeScreen)
                            if metrics.mode == .phonePortrait {
                                dismissHistoryOverlay()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    activeScreen.viewModel.clearHistory()
                                }
                            } else {
                                activeScreen.viewModel.clearHistory()
                            }
                        },
                        onDismiss: { dismissHistoryOverlay() },
                        onCopyEntry: { entry in copyHistoryEntryResultToPasteboard(entry, from: activeScreen.viewModel) },
                        onCopyOperationEntry: { entry in copyHistoryEntryOperationToPasteboard(entry, from: activeScreen.viewModel) },
                        presentLine: { [viewModel = activeScreen.viewModel] in viewModel.presentedHistoryLine($1, for: $0) }
                    )
                    .accessibilityPane(
                        title: localized("a11y.pane.history"),
                        closedAnnouncement: paneClosed("a11y.pane.history"),
                        onClose: { dismissHistoryOverlay() }
                    )
                }
            } else if activeOverlay == .vat {
                roundingOverlayPanel(metrics: metrics) {
                    CurrencyVATPanel(
                        value: activeScreen.viewModel.toolBase(for: .vat),
                        rate: vatRate,
                        presets: vatPresets,
                        currencyFractionDigits: currencyFractionDigits,
                        isRemoving: vatRemovesTax,
                        palette: palette,
                        localized: { localized($0) },
                        format: { activeScreen.viewModel.formattedCurrencyAmount($0, fractionDigits: currencyFractionDigits) },
                        formatRate: { activeScreen.viewModel.formattedValue(RateEntry.roundedForDisplay($0), includingCurrency: false) },
                        onRateChange: { vatRate = $0; triggerActionFeedback() },
                        rateEditor: rateEditor,
                        onPresetEdited: { slot, rate in
                            editPreset(slot, to: rate, in: vatPresets) { storedVATPresetOverrides = $0 }
                        },
                        onDirectionChange: { vatRemovesTax = $0; triggerActionFeedback() },
                        onResult: { result in
                            let viewModel = activeScreen.viewModel
                            viewModel.applyLiveToolResult(result, tool: .vat, base: viewModel.toolBase(for: .vat), describedBy: vatSummary())
                        },
                        onRemove: {
                            activeScreen.viewModel.removeLiveToolResult(.vat)
                            dismissActiveOverlay()
                        },
                        onDismiss: { dismissActiveOverlay() }
                    )
                    .padding(.bottom, roundingPanelBottomInset(mode: metrics.mode, isUpsideDown: counterRotatesForUpsideDownPortrait, safeAreaBottom: safeAreaInsets.bottom))
                    .paneHeightLimit(paneMaxHeight)
                    .accessibilityPane(
                        title: localized("currency.vat.title"),
                        closedAnnouncement: paneClosed("currency.vat.title"),
                        onClose: { dismissActiveOverlay() }
                    )
                }
            } else if activeOverlay == .tip {
                roundingOverlayPanel(metrics: metrics) {
                    CurrencyTipPanel(
                        bill: activeScreen.viewModel.toolBase(for: .tip),
                        rate: tipRate,
                        presets: tipPresets,
                        currencyFractionDigits: currencyFractionDigits,
                        palette: palette,
                        localized: { localized($0) },
                        format: { activeScreen.viewModel.formattedCurrencyAmount($0, fractionDigits: currencyFractionDigits) },
                        formatRate: { activeScreen.viewModel.formattedValue(RateEntry.roundedForDisplay($0), includingCurrency: false) },
                        onRateChange: { tipRate = $0; triggerActionFeedback() },
                        rateEditor: rateEditor,
                        onPresetEdited: { slot, rate in
                            editPreset(slot, to: rate, in: tipPresets) { storedTipPresetOverrides = $0 }
                        },
                        onResult: { result in
                            let viewModel = activeScreen.viewModel
                            viewModel.applyLiveToolResult(result, tool: .tip, base: viewModel.toolBase(for: .tip), describedBy: tipSummary())
                        },
                        onTipOff: { activeScreen.viewModel.removeLiveToolResult(.tip, clearingOperationLine: true) },
                        onRemove: {
                            activeScreen.viewModel.removeLiveToolResult(.tip)
                            dismissActiveOverlay()
                        },
                        onDismiss: { dismissActiveOverlay() }
                    )
                    .padding(.bottom, roundingPanelBottomInset(mode: metrics.mode, isUpsideDown: counterRotatesForUpsideDownPortrait, safeAreaBottom: safeAreaInsets.bottom))
                    .paneHeightLimit(paneMaxHeight)
                    .accessibilityPane(
                        title: localized("currency.tip.title"),
                        closedAnnouncement: paneClosed("currency.tip.title"),
                        onClose: { dismissActiveOverlay() }
                    )
                }
            } else if activeOverlay == .unit {
                roundingOverlayPanel(metrics: metrics) {
                    let screen = activeScreen
                    let viewModel = screen.viewModel
                    MeasurementUnitPanel(
                        settings: viewModel.measurementSettings,
                        autoUnit: viewModel.measurementAutoUnit,
                        power: viewModel.measurementResultPower,
                        numberStyle: viewModel.numberFormatStyle,
                        palette: palette,
                        localized: { localized($0) },
                        onChange: { settings in
                            viewModel.setMeasurementSettings(settings)
                            // Remembered per calculator page (#139).
                            updateSettings(of: screen) { $0.measurementSettings = settings.serialized }
                            triggerActionFeedback()
                        },
                        onDismiss: { dismissActiveOverlay() }
                    )
                    .padding(.bottom, roundingPanelBottomInset(mode: metrics.mode, isUpsideDown: counterRotatesForUpsideDownPortrait, safeAreaBottom: safeAreaInsets.bottom))
                    .paneHeightLimit(paneMaxHeight)
                    .accessibilityPane(
                        title: localized("measure.pane.title"),
                        closedAnnouncement: paneClosed("measure.pane.title"),
                        onClose: { dismissActiveOverlay() }
                    )
                }
            } else if activeOverlay == .rounding {
                roundingOverlayPanel(metrics: metrics) {
                    IOSRoundingPanel(
                        palette: palette,
                        metrics: metrics,
                        isEnabled: activeScreen.viewModel.isResultRoundingEnabled,
                        precision: activeScreen.viewModel.resultRoundingPrecision,
                        maxPrecision: activeScreen.viewModel.maxResultRoundingPrecision,
                        spokenValue: spokenDisplayValue(of: activeScreen.viewModel),
                        bottomSafeAreaInset: roundingPanelBottomInset(mode: metrics.mode, isUpsideDown: counterRotatesForUpsideDownPortrait, safeAreaBottom: safeAreaInsets.bottom),
                        isUpsideDownPortrait: counterRotatesForUpsideDownPortrait,
                        onSelectionChanged: { digits in
                            if let digits {
                                activeScreen.viewModel.setResultRoundingPrecision(digits)
                            } else {
                                activeScreen.viewModel.removeResultRounding()
                            }
                        },
                        onTickSelectionChanged: {
                            triggerActionFeedback()
                        },
                        onDisableAndDismiss: {
                            activeScreen.viewModel.removeResultRounding()
                            dismissActiveOverlay()
                        },
                        onDismiss: { dismissActiveOverlay() }
                    )
                    .paneHeightLimit(paneMaxHeight)
                    .accessibilityPane(
                        title: localized("rounding.title"),
                        closedAnnouncement: paneClosed("rounding.title"),
                        onClose: { dismissActiveOverlay() }
                    )
                }
            }
        }
        .paneTextScale(paneTextScale)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // Width constraint for rounding panel in landscape mode
    private static let landscapeRoundingPanelWidthRatio: CGFloat = 0.75

    /// Provides the bottom safe area inset for the rounding panel based on layout mode and orientation.
    /// - Parameters:
    ///   - mode: The current layout mode (portrait, landscape, or padWide)
    ///   - isUpsideDown: Whether the device is rotated upside-down
    ///   - safeAreaBottom: The bottom safe area inset value
    /// - Returns: The inset value to apply (0 in upside-down portrait, otherwise based on mode and orientation)
    private func roundingPanelBottomInset(mode: IOSLayoutMode, isUpsideDown: Bool, safeAreaBottom: CGFloat) -> CGFloat {
        guard mode == .phonePortrait else { return 0 }
        return isUpsideDown ? 0 : safeAreaBottom
    }

    @ViewBuilder
    func roundingOverlayPanel<Content: View>(metrics: IOSLayoutMetrics, @ViewBuilder content: () -> Content) -> some View {
        if metrics.usesBottomOverlaySheet {
            if metrics.mode == .phonePortrait {
                content()
                    .frame(maxWidth: .infinity)
                    .background(
                        palette.historyBackground
                            .ignoresSafeArea(edges: counterRotatesForUpsideDownPortrait ? .top : .bottom)
                    )
                    // Book: over the focused calculator half only (#132, #168).
                    .padding(.leading, foldPaneLeadingInset(metrics: metrics))
                    .padding(.trailing, foldPaneTrailingInset(metrics: metrics))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .ignoresSafeArea(edges: counterRotatesForUpsideDownPortrait ? .top : .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if metrics.mode == .phoneLandscape {
                // In landscape, rounding panel should stretch to full width with background filling safe areas.
                // First constrain to a percentage, then expand to fill available width.
                content()
                    .frame(maxWidth: UIScreen.main.bounds.width * Self.landscapeRoundingPanelWidthRatio)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, metrics.overlayBottomPadding)
                    .background(
                        // Background extends to all edges
                        palette.historyBackground
                            .ignoresSafeArea()
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .ignoresSafeArea(edges: [.leading, .trailing, .bottom])
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                content()
                    .frame(width: metrics.overlayPanelWidth)
                    .padding(.bottom, metrics.overlayBottomPadding)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        } else {
            content()
                .frame(width: metrics.overlayPanelWidth)
                .padding(.bottom, metrics.overlayBottomPadding)
                .padding(.trailing, metrics.outerPadding + padPaneTrailingInset(metrics: metrics))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                // Up from the bottom into its place, never in from the side (#172).
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    func showsOverlayScrim(metrics: IOSLayoutMetrics) -> Bool {
        showsDuoSettings || (activeOverlay != nil && (activeOverlay != .history || metrics.usesOverlayHistory))
    }

    func startDeviceOrientationObservation() {
#if canImport(UIKit)
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
#endif
    }

    func stopDeviceOrientationObservation() {
#if canImport(UIKit)
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
#endif
    }

    /// iPhones do not turn the screen upside down, so the app turns its own
    /// content round and asks for portrait. `atLaunch` is the first reading,
    /// which can be stale (the iPhone Duo reports "upside down" at launch while
    /// open in book position, #132), so it only counts if the screen really is
    /// in portrait; later readings come from turning the device.
    func syncPhoneUpsideDownPresentation(atLaunch: Bool = false) {
#if canImport(UIKit)
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            counterRotatesForUpsideDownPortrait = false
            return
        }

        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeWindowScene = windowScenes.first(where: { $0.activationState == .foregroundActive }) ?? windowScenes.first
        let interfaceIsPortrait = activeWindowScene?.effectiveGeometry.interfaceOrientation.isPortrait ?? true

        // The iPhone Duo's inner display (#132, #169). Its device orientation
        // is read in the folded phone's frame, a quarter turn from the inner
        // display: open in book position it reports portrait or upside down,
        // and in top/bottom position it reports landscape. The interface
        // orientation is asked for outright from each reading, because a
        // request made for the front display stays with the scene otherwise,
        // even across a relaunch, and the display stops turning. Upside-down
        // portrait is refused by the view controller (an iPhone's), so that
        // top/bottom position gets portrait and turns its content round, as
        // the iPhone does. The folded front display is an iPhone screen and
        // keeps the handling below.
        if let bounds = activeWindowScene?.windows.first?.bounds, min(bounds.width, bounds.height) >= 600 {
            let orientations: UIInterfaceOrientationMask
            switch UIDevice.current.orientation {
            case .portraitUpsideDown: orientations = .landscapeRight
            case .portrait: orientations = .landscapeLeft
            case .landscapeLeft, .landscapeRight: orientations = .portrait
            default:
                // Face up, face down and unknown say nothing about which way
                // round the display is, so a request already made for it
                // stands, with its correction. Before any was made, release
                // whatever the front display asked for.
                if holdsInnerDisplayOrientation { return }
                orientations = .all
            }
            counterRotatesForUpsideDownPortrait = UIDevice.current.orientation == .landscapeRight
            holdsInnerDisplayOrientation = true
            activeWindowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: orientations)) { _ in }
            return
        }

        switch UIDevice.current.orientation {
        case .portraitUpsideDown where !atLaunch || interfaceIsPortrait:
            counterRotatesForUpsideDownPortrait = true
            holdsInnerDisplayOrientation = false
            activeWindowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
        case .portrait, .landscapeLeft, .landscapeRight:
            // Upside down asked for portrait, and that request holds, as does
            // one the Duo's inner display made before it was folded. Ask for
            // the orientation the device is in now, which turns the screen,
            // then give rotation back to the system once it has turned.
            if counterRotatesForUpsideDownPortrait || holdsInnerDisplayOrientation {
                holdsInnerDisplayOrientation = false
                let current: UIInterfaceOrientationMask
                switch UIDevice.current.orientation {
                case .landscapeLeft: current = .landscapeRight
                case .landscapeRight: current = .landscapeLeft
                default: current = .portrait
                }
                activeWindowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: current)) { _ in }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    activeWindowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: .allButUpsideDown)) { _ in }
                }
            }
            counterRotatesForUpsideDownPortrait = false
        default:
            counterRotatesForUpsideDownPortrait = false
        }
#else
        counterRotatesForUpsideDownPortrait = false
#endif
    }

    func reconcileDisplayLayoutAfterOrientationChange() {
        // Landscape-only gesture exclusion frames are no longer valid after rotation.
        landscapeDisplayGlobalFrameByScreen.removeAll()

        // Portrait display stack height is measured from the rendered layout.
        // Clear it on rotation so the next pass uses fresh geometry instead of a stale orientation.
        portraitDisplayStackHeightByScreen.removeAll()

        // If orientation is currently landscape and the user had scrolled up,
        // ensure result visibility is restored on the active screen.
        if isCurrentDeviceLandscapeOrientation() {
            resetLandscapeDisplayScroll(for: activeScreen)
        }
    }

    func isCurrentDeviceLandscapeOrientation() -> Bool {
#if canImport(UIKit)
        switch UIDevice.current.orientation {
        case .landscapeLeft, .landscapeRight:
            return true
        default:
            return false
        }
#else
        return false
#endif
    }

    func isActiveUpsideDownPortraitMode(metrics: IOSLayoutMetrics) -> Bool {
        guard metrics.mode == .phonePortrait else { return false }
        return counterRotatesForUpsideDownPortrait
    }

    func updateDisplayShimmerParallax() {
#if canImport(UIKit)
        guard supportsDisplayShimmerMotionParallax() else {
            displayShimmerParallaxOffset = .zero
            displayShimmerAngleDegrees = displayShimmerBaseAngle()
            return
        }
        if displayMotionManager.isDeviceMotionActive {
            return
        }

        let allowsTranslation = supportsDisplayShimmerTranslation()
        var targetOffset: CGSize = allowsTranslation ? displayShimmerParallaxOffset : .zero
        var targetAngle: Double = displayShimmerAngleDegrees

        switch UIDevice.current.orientation {
        case .portrait:
            targetOffset = .zero
            targetAngle = -28
        case .portraitUpsideDown:
            targetOffset = .zero
            targetAngle = 152
        case .landscapeLeft:
            targetOffset = allowsTranslation ? CGSize(width: -1.0, height: 0) : .zero
            targetAngle = -62
        case .landscapeRight:
            targetOffset = allowsTranslation ? CGSize(width: 1.0, height: 0) : .zero
            targetAngle = 22
        default:
            break
        }

        animateIfAllowed(.easeOut(duration: 0.65)) {
            displayShimmerParallaxOffset = targetOffset
            displayShimmerAngleDegrees = targetAngle
        }
#else
        displayShimmerParallaxOffset = .zero
#endif
    }

    func displayShimmerHorizontalGravityComponent(gravityX: Double, gravityY: Double) -> Double {
#if canImport(UIKit)
        switch UIDevice.current.orientation {
        case .landscapeLeft:
            return -gravityY
        case .landscapeRight:
            return gravityY
        case .portraitUpsideDown:
            return -gravityX
        default:
            return gravityX
        }
#else
        return gravityX
#endif
    }

    func displayShimmerBaseAngle() -> Double {
#if canImport(UIKit)
        switch UIDevice.current.orientation {
        case .portraitUpsideDown:
            return 152
        case .landscapeLeft:
            return -62
        case .landscapeRight:
            return 22
        default:
            return -28
        }
#else
        return -28
#endif
    }

    func startDisplayShimmerFallbackAnimation() {
        guard !reduceMotionEnabled else {
            displayFallbackParallaxAnimating = false
            displayShimmerParallaxOffset = .zero
            return
        }
        guard !displayFallbackParallaxAnimating else { return }
        displayFallbackParallaxAnimating = true
        displayShimmerAngleDegrees = displayShimmerBaseAngle()
        displayShimmerParallaxOffset = CGSize(width: -1.4, height: 0)
        withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) {
            displayShimmerParallaxOffset = CGSize(width: 1.4, height: 0)
        }
    }

    func stopDisplayShimmerFallbackAnimation() {
        guard displayFallbackParallaxAnimating else { return }
        displayFallbackParallaxAnimating = false
        animateIfAllowed(.easeOut(duration: 0.12)) {
            displayShimmerParallaxOffset = .zero
        }
    }

    func startDisplayShimmerParallaxMotion() {
        guard !reduceMotionEnabled else {
            displayShimmerParallaxOffset = .zero
            displayShimmerAngleDegrees = displayShimmerBaseAngle()
            stopDisplayShimmerFallbackAnimation()
            return
        }
#if canImport(UIKit) && canImport(CoreMotion)
        guard supportsDisplayShimmerMotionParallax() else {
            displayShimmerParallaxOffset = .zero
            stopDisplayShimmerFallbackAnimation()
            return
        }
        guard !showSettingsSheet else {
            stopDisplayShimmerFallbackAnimation()
            return
        }
        if displayMotionManager.isDeviceMotionActive {
            return
        }
        guard displayMotionManager.isDeviceMotionAvailable else {
            startDisplayShimmerFallbackAnimation()
            return
        }

        stopDisplayShimmerFallbackAnimation()

        displayMotionManager.deviceMotionUpdateInterval = 1.0 / 30.0
        let motionQueue = OperationQueue()
        motionQueue.name = "enterCalc.deviceMotion"
        motionQueue.maxConcurrentOperationCount = 1
        motionQueue.qualityOfService = .userInteractive

        displayMotionManager.startDeviceMotionUpdates(to: motionQueue) { motion, error in
            if let error {
                _ = error
                return
            }
            guard let motion else { return }

            let isPadDevice = UIDevice.current.userInterfaceIdiom == .pad
            let allowsTranslation = supportsDisplayShimmerTranslation()
            let maxOffset: CGFloat = isPadDevice ? 5.6 : 5.2
            let horizontalGravity = displayShimmerHorizontalGravityComponent(
                gravityX: motion.gravity.x,
                gravityY: motion.gravity.y
            )
            let rawX = max(-maxOffset, min(maxOffset, CGFloat(horizontalGravity) * maxOffset))
            let targetOffset = allowsTranslation ? CGSize(width: rawX, height: 0) : .zero
            let targetAngle = displayShimmerBaseAngle() + horizontalGravity * 30

            DispatchQueue.main.async {
                guard !showSettingsSheet else { return }

                // Heavier smoothing plus capped per-update steps prevents abrupt pops on fast motion.
                let smoothing: CGFloat = 0.92
                let maxOffsetStep: CGFloat = isPadDevice ? 0.252 : 0.28
                if allowsTranslation {
                    let nextOffsetX = displayShimmerParallaxOffset.width * smoothing + targetOffset.width * (1 - smoothing)
                    let nextOffsetY = displayShimmerParallaxOffset.height * smoothing + targetOffset.height * (1 - smoothing)
                    let deltaX = max(-maxOffsetStep, min(maxOffsetStep, nextOffsetX - displayShimmerParallaxOffset.width))
                    let deltaY = max(-maxOffsetStep, min(maxOffsetStep, nextOffsetY - displayShimmerParallaxOffset.height))
                    displayShimmerParallaxOffset = CGSize(
                        width: displayShimmerParallaxOffset.width + deltaX,
                        height: displayShimmerParallaxOffset.height + deltaY
                    )
                } else {
                    displayShimmerParallaxOffset = .zero
                }

                if !displayShimmerIntroActive {
                    let angleSmoothing: Double = 0.94
                    let maxAngleStep: Double = 3.2
                    let nextAngle = displayShimmerAngleDegrees * angleSmoothing + targetAngle * (1 - angleSmoothing)
                    let angleDelta = max(-maxAngleStep, min(maxAngleStep, nextAngle - displayShimmerAngleDegrees))
                    displayShimmerAngleDegrees += angleDelta
                }
            }
        }
#else
        startDisplayShimmerFallbackAnimation()
#endif
    }

    func stopDisplayShimmerParallaxMotion() {
#if canImport(CoreMotion)
        if displayMotionManager.isDeviceMotionActive {
            displayMotionManager.stopDeviceMotionUpdates()
        }
#endif
        stopDisplayShimmerFallbackAnimation()
    }

    func supportsDisplayShimmerMotionParallax() -> Bool {
        guard !reduceMotionEnabled else { return false }
#if canImport(UIKit)
        let idiom = UIDevice.current.userInterfaceIdiom
        return idiom == .phone || idiom == .pad
#else
        return false
#endif
    }

        func supportsDisplayShimmerTranslation() -> Bool {
            false
        }

    @ViewBuilder
    func layoutBody(metrics: IOSLayoutMetrics) -> some View {
        let usesLandscapeNavigationRail = metrics.usesLandscapeNavigationRail
        let fullLandscapeRailWidth = metrics.headerButtonSize + 4
        let padWideLandscapeRailWidth = fullLandscapeRailWidth * 0.5 + 13
        let landscapeRailWidth = usesLandscapeNavigationRail
            ? (metrics.mode == .padWide ? padWideLandscapeRailWidth : fullLandscapeRailWidth)
            : 0
        let pageSpacing = metrics.usesInlineLandscapeHistory
            ? metrics.historyPanelWidth + metrics.outerPadding * 2
            : (usesLandscapeNavigationRail ? max(metrics.sectionSpacing * 4, metrics.outerPadding * 1.5) : 0)

        let pager = CalculatorScreenPager(
            pagingAxis: .horizontal,
            pageSpacing: pageSpacing,
            pageCount: screenStore.screenCount,
            activeIndex: screenStore.activeIndex,
            canMoveBackward: screenStore.activeIndex > 0,
            canMoveForward: screenStore.activeIndex < screenStore.screenCount - 1,
            canCreateTrailingPage: screenStore.canCreateScreen && screenStore.activeIndex == screenStore.screenCount - 1,
            onMoveBackward: { navigateToScreen(at: screenStore.activeIndex - 1) },
            onMoveForward: { navigateToScreen(at: screenStore.activeIndex + 1) },
            onRequestCreateTrailingPage: { createScreenAfterActive() },
            canCloseUpward: metrics.mode == .phonePortrait && !activeScreen.isHomeScreen && activeOverlay == nil,
            upwardCloseThreshold: max(90, metrics.displayHeight * 0.7),
            onCloseUpward: { closeActiveScreen() },
            activationThresholdRatio: 0.4,
            trailingPlaceholder: AnyView(trailingNewScreenPlaceholder(metrics: metrics)),
            transitionOverlayColor: palette.surface,
            isGestureDisabled: isInteractionDisabled
        ) { index in
            screenBody(metrics: metrics, screen: screenStore.screens[index])
        }
        .frame(maxWidth: .infinity, alignment: .top)

        if metrics.foldPosture == .book {
            bookLayout(metrics: metrics)
        } else if metrics.mode == .padWide {
            padWideLayout(metrics: metrics, pager: pager)
        } else if usesLandscapeNavigationRail {
            HStack(spacing: metrics.sectionSpacing) {
                landscapeNavigationRail(
                    metrics: metrics,
                    screen: activeScreen,
                    showsPaginationIndicator: screenStore.screenCount > 1
                )
                .frame(width: landscapeRailWidth)
                .frame(maxHeight: .infinity)

                pager
            }
            .padding(metrics.mode == .phoneLandscape ? metrics.landscapeCornerInsets : EdgeInsets())
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        } else {
            pager
                // The neighbouring pages and the new-page placeholder stay
                // inside the page area, out of a side safe area such as the
                // iPhone Duo front display's camera strip (#132).
                .clipped()
                .overlay(alignment: .bottom) {
                    fixedPaginationOverlay(metrics: metrics, screen: activeScreen)
                }
                // The Duo's front display: the header buttons in its strip.
                .overlay(alignment: .topTrailing) {
                    if metrics.usesTrailingRail {
                        trailingRail(metrics: metrics, screen: activeScreen, half: nil)
                    }
                }
        }
    }

    /// One set of page dots over the pager, in the space every page reserves
    /// at its bottom, so the dots stay fixed while pages slide beneath them.
    @ViewBuilder
    func fixedPaginationOverlay(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession, activeIndex: Int? = nil) -> some View {
        fadingPaginationIndicator(metrics: metrics, screen: screen, isVisible: screenStore.screenCount > 1, activeIndex: activeIndex)
            .frame(height: metrics.pageIndicatorHeight, alignment: .top)
            .frame(maxWidth: .infinity)
            .padding(.bottom, metrics.bottomPadding)
    }

    /// The iPhone Duo held like a book (#132, #168): the left half shows the
    /// right calculator's history, or a second calculator paging through the
    /// same screens. Each half has its own pager and page dots, and history
    /// sits outside the right half's pager, so it stays put while pages slide.
    /// The right half loses the camera's safe area, so the left calculator
    /// is made the same width as the right one, centred in its own colour
    /// before `foldDividerX`; history keeps the whole half.
    @ViewBuilder
    func bookLayout(metrics: IOSLayoutMetrics) -> some View {
        let leftHalfWidth = metrics.foldCalculatorMinX - IOSLayoutMetrics.foldGap
        HStack(spacing: 0) {
            Group {
                if let leftIndex = screenStore.secondaryIndex {
                    bookHalfPager(metrics: metrics, half: .left, activeIndex: leftIndex)
                        .frame(width: metrics.foldDividerX)
                } else {
                    bookHistoryColumn(metrics: metrics, screen: screenStore.activeScreen)
                }
            }
            .frame(width: leftHalfWidth, alignment: .leading)
            .frame(maxHeight: .infinity)

            bookHalfPager(metrics: metrics, half: .right, activeIndex: screenStore.activeIndex)
                .padding(.leading, IOSLayoutMetrics.foldGap)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// The iPad in landscape (#172): the Duo's inner display brought over.
    /// One calculator keeps the history column beside it; the dual-mode
    /// button in the rail opens a second calculator in the history's place,
    /// each half paging the shared screens on its own, as in book position.
    /// The rail stands at the trailing edge, with the page dots under each
    /// pager rather than in it.
    @ViewBuilder
    func padWideLayout<Pager: View>(metrics: IOSLayoutMetrics, pager: Pager) -> some View {
        HStack(spacing: 0) {
            if showsSecondaryCalculator, let leftIndex = screenStore.secondaryIndex {
                bookHalfPager(metrics: metrics, half: .left, activeIndex: leftIndex)
                    .frame(width: metrics.outerPadding + metrics.padHalfCalculatorWidth + metrics.padHalfGap / 2)
                    .frame(maxHeight: .infinity)

                bookHalfPager(metrics: metrics, half: .right, activeIndex: screenStore.activeIndex)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                pager
                    .clipped()
                    .overlay(alignment: .bottom) {
                        fixedPaginationOverlay(metrics: metrics, screen: activeScreen)
                    }
            }

            padRail(metrics: metrics)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// The iPad's rail: the Duo's, for the selected calculator, with the
    /// history's trash while the history column shows (#172).
    @ViewBuilder
    func padRail(metrics: IOSLayoutMetrics) -> some View {
        let half: DuoHalf? = showsSecondaryCalculator ? focusedPagingHalf : nil
        let screen = activeScreen
        let colours = screenStore.activeScreen
        VStack(spacing: metrics.headerSpacing) {
            if metrics.supportsTwoCalculators {
                dualModeControl(metrics: metrics, screen: screen, colours: colours)
            }

            settingsButton(metrics: metrics, screen: screen, half: half, colours: colours)

            if metrics.showsHistoryButton {
                historyButton(metrics: metrics, screen: screen, half: half, colours: colours)
            } else if !screen.viewModel.history.isEmpty {
                landscapeHistoryClearButton(
                    metrics: metrics,
                    screen: screen,
                    buttonSize: metrics.headerButtonSize,
                    iconSize: metrics.headerIconFontSize
                )
            }

            if screen.settings.disablesSwipeDownToRound {
                roundingButton(metrics: metrics, screen: screen, half: half, colours: colours)
            }

            pageActionButton(metrics: metrics, screen: screen, half: half, colours: colours)
        }
        .frame(width: metrics.padRailWidth)
        .padding(.top, metrics.topPadding + metrics.contentTopPadding)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    func bookHalfPager(metrics: IOSLayoutMetrics, half: DuoHalf, activeIndex: Int) -> some View {
        let screen = screenStore.screens[activeIndex]
        let pager = CalculatorScreenPager(
            pagingAxis: .horizontal,
            pageSpacing: 0,
            pageCount: screenStore.screenCount,
            activeIndex: activeIndex,
            canMoveBackward: activeIndex > 0,
            canMoveForward: activeIndex < screenStore.screenCount - 1,
            // A swipe past the last page opens a new screen on this half,
            // as on the front display.
            canCreateTrailingPage: screenStore.canCreateScreen && activeIndex == screenStore.screenCount - 1,
            onMoveBackward: { navigateToScreen(at: activeIndex - 1, half: half) },
            onMoveForward: { navigateToScreen(at: activeIndex + 1, half: half) },
            onRequestCreateTrailingPage: { createScreenBySwipe(on: half) },
            // Any screen closes from the left half, see `closeScreen(in:)`.
            canCloseUpward: (half == .left || !screen.isHomeScreen) && activeOverlay == nil,
            upwardCloseThreshold: max(90, metrics.displayHeight * 0.7),
            onCloseUpward: { closeScreen(in: half) },
            activationThresholdRatio: 0.4,
            trailingPlaceholder: AnyView(trailingNewScreenPlaceholder(metrics: metrics, screen: screen)),
            transitionOverlayColor: palette(for: screen).surface,
            isGestureDisabled: isInteractionDisabled,
            animatesPageChanges: !halvesHoldingStill.contains(half)
        ) { index in
            bookHalfPage(metrics: metrics, screen: screenStore.screens[index], half: half, isActivePage: index == activeIndex)
        }
        .clipped()
        // Nothing in this half moves while the other half closes a screen
        // this one was not showing (#168).
        .transaction { transaction in
            if halvesHoldingStill.contains(half) {
                transaction.animation = nil
            }
        }
        .overlay(alignment: .bottom) {
            fixedPaginationOverlay(metrics: metrics, screen: screen, activeIndex: activeIndex)
                .opacity(isInactiveCalculator(half) ? 0.5 : 1)
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in focusHalf(half) }
        )
        // The rail in the strip past the safe area, for the selected
        // calculator; it hangs off the right pager, which is always there,
        // but outside its focus gesture above: a touch on the rail must not
        // select the right calculator, or the 1 | 2 button would switch and
        // switch straight back (#168).
        .overlay(alignment: .topTrailing) {
            if half == .right, metrics.usesTrailingRail {
                trailingRail(metrics: metrics, screen: activeScreen, half: focusedPagingHalf)
            }
        }

        // With two calculators, VoiceOver says which one it is in.
        if showsSecondaryCalculator {
            pager
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text(localized(half == .left ? "a11y.half.leftCalculator" : "a11y.half.rightCalculator")))
                .accessibilityValue(Text(focusedHalf == half ? localized("a11y.half.active") : ""))
        } else {
            pager
        }
    }

    /// The Duo's rail: the header buttons one above the other in the strip
    /// beyond the trailing safe area, under the time and the status ring
    /// that iOS draws around the camera, and lined up with them (#168).
    /// Goes on the pager as an overlay, offset into the strip. In book
    /// position it serves the selected calculator, with a dual-mode button
    /// on top that becomes the 1 | 2 toggle once both halves show one.
    func trailingRail(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession, half: DuoHalf?) -> some View {
        // The strip is the right calculator's, so the buttons take its
        // colours even while they serve the left one (#168).
        let colours = screenStore.activeScreen
        return VStack(spacing: metrics.headerSpacing) {
            if metrics.foldPosture == .book {
                dualModeControl(metrics: metrics, screen: screen, colours: colours)
            }

            settingsButton(metrics: metrics, screen: screen, half: half, colours: colours)

            if metrics.showsHistoryButton {
                historyButton(metrics: metrics, screen: screen, half: half, colours: colours)
            }

            if screen.settings.disablesSwipeDownToRound {
                roundingButton(metrics: metrics, screen: screen, half: half, colours: colours)
            }

            pageActionButton(metrics: metrics, screen: screen, half: half, colours: colours)
        }
        .frame(width: IOSLayoutMetrics.trailingRailCentreInset * 2)
        .padding(.top, metrics.trailingRailTopInset)
        .offset(x: IOSLayoutMetrics.trailingRailCentreInset * 2)
    }

    /// Book: one calculator, a button that opens the second; two, a button
    /// showing the selected calculator's number, 1 for the left and 2 for
    /// the right, that switches to the other: the rail, the keys and the
    /// panes serve the selected one (#168).
    @ViewBuilder
    func dualModeControl(
        metrics: IOSLayoutMetrics,
        screen: CalculatorScreenSession,
        colours: CalculatorScreenSession? = nil
    ) -> some View {
        let palette = self.palette(for: colours ?? screen)
        let localized = self.localizer(for: screen)
        if showsSecondaryCalculator {
            let isLeft = focusedHalf == .left
            Button {
                switchCalculatorHalf()
            } label: {
                Image(systemName: isLeft ? "1.circle.fill" : "2.circle.fill")
                    .font(EnterCalcFont.appFont(size: metrics.headerIconFontSize))
                    .frame(width: metrics.headerButtonSize, height: metrics.headerButtonSize)
                    .foregroundStyle(palette.textPrimary)
            }
            .buttonStyle(IOSPressedButtonStyle(cornerRadius: metrics.headerCornerRadius, overlayColor: palette.headerHover))
            .accessibilityLabel(Text(localized(isLeft ? "a11y.half.leftCalculator" : "a11y.half.rightCalculator")))
            .accessibilityHint(Text(localized(isLeft ? "a11y.half.rightCalculator" : "a11y.half.leftCalculator")))
        } else {
            Button {
                enterDualMode()
            } label: {
                Image(systemName: "rectangle.split.2x1")
                    .font(EnterCalcFont.appFont(size: metrics.headerIconFontSize))
                    .frame(width: metrics.headerButtonSize, height: metrics.headerButtonSize)
                    .foregroundStyle(palette.textPrimary)
            }
            .buttonStyle(IOSPressedButtonStyle(cornerRadius: metrics.headerCornerRadius, overlayColor: palette.headerHover))
            .disabled(!screenStore.canCreateScreen && screenStore.screenCount < 2)
            .accessibilityLabel(Text(localized("rail.dualMode")))
        }
    }

    func bookHalfPage(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession, half: DuoHalf, isActivePage: Bool) -> some View {
        pageContentWithPagination(metrics: metrics) {
            calculatorSurface(
                metrics: metrics,
                screen: screen,
                paginationBottomInset: paginationBottomInset(metrics: metrics),
                half: half,
                isActivePage: isActivePage
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding(.leading, half == .left ? metrics.sideBySideLeftCalculatorMinX : metrics.sideBySideRightHalfLeadingPadding)
        .padding(.trailing, half == .right ? metrics.outerPadding : metrics.sideBySideLeftHalfTrailingPadding)
        .padding(.top, metrics.topPadding)
        .padding(.bottom, metrics.bottomPadding)
    }

    /// History has no rail beside it here, so its trash sits in a header row
    /// level with the calculator's, styled like the gear and New Screen
    /// buttons.
    func bookHistoryColumn(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession) -> some View {
        pageContentWithPagination(metrics: metrics) {
            VStack(spacing: metrics.sectionSpacing) {
                HStack(alignment: .top, spacing: 0) {
                    if !screen.viewModel.history.isEmpty {
                        landscapeHistoryClearButton(
                            metrics: metrics,
                            screen: screen,
                            buttonSize: metrics.headerButtonSize,
                            iconSize: metrics.headerIconFontSize
                        )
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: metrics.headerHeight, alignment: .top)

                landscapeHistoryPane(metrics: metrics, screen: screen)
                    .frame(maxHeight: .infinity)
            }
            .padding(.top, metrics.contentTopPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.leading, metrics.outerPadding)
        .padding(.top, metrics.topPadding)
        .padding(.bottom, metrics.bottomPadding)
    }

    @ViewBuilder
    func paginationIndicator(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession, activeIndex: Int? = nil) -> some View {
        let palette = self.palette(for: screen)
        let usesLandscapeNavigationRail = metrics.usesLandscapeNavigationRail
        // A graphic, like a slider, so the same OS blue in light and dark (#137).
        let activePaginationColor = theme(for: screen) == .blue
            ? Color.white
            : palette.sliderTint
        let inactivePaginationColor = isDarkScheme(for: screen)
            ? palette.textSecondary.opacity(0.28)
            : palette.textPrimary.opacity(0.18)

        CalculatorScreenPageIndicator(
            axis: usesLandscapeNavigationRail && metrics.mode != .padWide ? .vertical : .horizontal,
            pageCount: screenStore.screenCount,
            activeIndex: activeIndex ?? screenStore.activeIndex,
            activeColor: activePaginationColor,
            inactiveColor: inactivePaginationColor,
            dotSize: metrics.pageIndicatorDotSize,
            spacing: metrics.pageIndicatorSpacing
        )
    }

    /// The page dots, always laid out and faded in only while there is more than
    /// one page. Hidden dots are not announced. The dots never take touches:
    /// they are display-only, and in portrait they sit over the pager, where
    /// they would otherwise swallow a swipe that starts on them.
    func fadingPaginationIndicator(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession, isVisible: Bool, activeIndex: Int? = nil) -> some View {
        paginationIndicator(metrics: metrics, screen: screen, activeIndex: activeIndex)
            .opacity(isVisible ? 1 : 0)
            .animation(reduceMotionEnabled ? nil : .easeInOut(duration: 0.25), value: isVisible)
            .allowsHitTesting(false)
            .accessibilityHidden(!isVisible)
    }

    @ViewBuilder
    func settingsButton(
        metrics: IOSLayoutMetrics,
        screen: CalculatorScreenSession,
        half: DuoHalf? = nil,
        buttonSize: CGFloat? = nil,
        iconSize: CGFloat? = nil,
        colours: CalculatorScreenSession? = nil
    ) -> some View {
        let palette = self.palette(for: colours ?? screen)
        let localized = self.localizer(for: screen)
        IOSContextMenuContainer(
            sections: clipboardContextMenuSections(
                for: screen.viewModel,
                settingsTitleKey: settingsTitleKey(for: screen),
                includeSettingsAction: true
            )
        ) {
            Button {
                // The card is placed by the focused half (#168).
                if let half { focusHalf(half) }
                openSettings()
            } label: {
                Image(systemName: "gearshape")
                    .font(EnterCalcFont.appFont(size: iconSize ?? metrics.headerIconFontSize))
                    .frame(width: buttonSize ?? metrics.headerButtonSize, height: buttonSize ?? metrics.headerButtonSize)
                    .foregroundStyle(palette.textPrimary)
            }
            .buttonStyle(IOSPressedButtonStyle(cornerRadius: metrics.headerCornerRadius, overlayColor: palette.headerHover))
            .accessibilityLabel(Text(localized(settingsTitleKey(for: screen))))
        }
        .frame(width: buttonSize ?? metrics.headerButtonSize, height: buttonSize ?? metrics.headerButtonSize)
    }

    @ViewBuilder
    func pageActionButton(
        metrics: IOSLayoutMetrics,
        screen: CalculatorScreenSession,
        half: DuoHalf? = nil,
        buttonSize: CGFloat? = nil,
        iconSize: CGFloat? = nil,
        colours: CalculatorScreenSession? = nil
    ) -> some View {
        let palette = self.palette(for: colours ?? screen)
        let localized = self.localizer(for: screen)
        let isFull = pageActionOpensScreen(for: screen, half: half) && !screenStore.canCreateScreen
        Button {
            handlePageAction(half: half)
        } label: {
            Image(systemName: pageActionImageName(for: screen, half: half))
                .font(EnterCalcFont.appFont(size: iconSize ?? metrics.headerIconFontSize))
                .frame(width: buttonSize ?? metrics.headerButtonSize, height: buttonSize ?? metrics.headerButtonSize)
                .foregroundStyle(palette.textPrimary)
        }
        .buttonStyle(IOSPressedButtonStyle(cornerRadius: metrics.headerCornerRadius, overlayColor: palette.headerHover))
        .disabled(isFull)
        .opacity(isFull ? 0.5 : 1)
        .accessibilityLabel(Text(localized(pageActionLabelKey(for: screen, half: half))))
    }

    @ViewBuilder
    func landscapeNavigationRail(
        metrics: IOSLayoutMetrics,
        screen: CalculatorScreenSession,
        showsPaginationIndicator: Bool
    ) -> some View {
        let railButtonSize = metrics.mode == .padWide ? metrics.headerButtonSize * 0.5 + 7 : metrics.headerButtonSize + 4
        let padWideRailIconOffsetX: CGFloat = metrics.mode == .padWide ? 14 : 0
        let railAlignment: Alignment = metrics.mode == .padWide ? .top : .topLeading
        let buttonAlignment: Alignment = metrics.mode == .padWide ? .trailing : .leading
        let topRailInset: CGFloat = metrics.mode == .padWide ? 35 : 5
        let bottomRailInset: CGFloat = metrics.mode == .padWide ? 15 : 0

        VStack(spacing: 0) {
            pageActionButton(
                metrics: metrics,
                screen: screen,
                buttonSize: railButtonSize,
                iconSize: metrics.headerIconFontSize + 2
            )
            .padding(.top, topRailInset)
            .offset(x: padWideRailIconOffsetX, y: metrics.mode == .padWide ? 5 : 0)
            .frame(maxWidth: .infinity, alignment: buttonAlignment)

            if metrics.usesInlineLandscapeHistory && !screen.viewModel.history.isEmpty {
                landscapeHistoryClearButton(
                    metrics: metrics,
                    screen: screen
                )
                .padding(.top, max(8, metrics.sectionSpacing) + (metrics.mode == .padWide ? 20 : 0))
                .offset(x: padWideRailIconOffsetX)
                .frame(maxWidth: .infinity, alignment: buttonAlignment)
            }

            if screen.settings.disablesSwipeDownToRound {
                roundingButton(
                    metrics: metrics,
                    screen: screen,
                    buttonSize: railButtonSize,
                    iconSize: metrics.headerIconFontSize + 2
                )
                .frame(maxWidth: .infinity, alignment: buttonAlignment)
            }

            Spacer(minLength: metrics.sectionSpacing)

            fadingPaginationIndicator(metrics: metrics, screen: screen, isVisible: showsPaginationIndicator)
                .frame(maxWidth: .infinity, alignment: buttonAlignment)

            Spacer(minLength: metrics.sectionSpacing)

            settingsButton(
                metrics: metrics,
                screen: screen,
                buttonSize: railButtonSize,
                iconSize: metrics.headerIconFontSize + 2
            )
            .padding(.bottom, bottomRailInset)
            .offset(x: padWideRailIconOffsetX, y: metrics.mode == .padWide ? -3 : 0)
            .frame(maxWidth: .infinity, alignment: buttonAlignment)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: railAlignment)
    }

    @ViewBuilder
    func landscapeHistoryClearButton(
        metrics: IOSLayoutMetrics,
        screen: CalculatorScreenSession,
        buttonSize: CGFloat? = nil,
        iconSize: CGFloat? = nil
    ) -> some View {
        let palette = self.palette(for: screen)
        let localized = self.localizer(for: screen)
        let buttonSize = buttonSize ?? (metrics.mode == .padWide ? metrics.headerButtonSize * 0.5 + 7 : metrics.headerButtonSize + 4)
        let iconSize = iconSize ?? metrics.headerIconFontSize + 2

        Button {
            triggerHistoryClearFeedback(for: screen)
            screen.viewModel.clearHistory()
        } label: {
            Image(systemName: "trash")
                .font(EnterCalcFont.appFont(size: iconSize))
                .frame(width: buttonSize, height: buttonSize)
                .foregroundStyle(palette.textPrimary)
        }
        .buttonStyle(IOSPressedButtonStyle(cornerRadius: metrics.headerCornerRadius, overlayColor: palette.headerHover))
        .accessibilityLabel(Text(localized("history.clear")))
    }

    func triggerHistoryClearFeedback(for screen: CalculatorScreenSession) {
        historyClearFeedbackVersionByScreen[screen.id, default: 0] += 1
    }

    func historyClearFeedbackVersion(for screen: CalculatorScreenSession) -> Int {
        historyClearFeedbackVersionByScreen[screen.id, default: 0]
    }

    @ViewBuilder
    func pageContentWithPagination<Content: View>(
        metrics: IOSLayoutMetrics,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        GeometryReader { geometry in
            let usesLandscapeNavigationRail = metrics.usesLandscapeNavigationRail
            // The dots' space is always reserved, even with a single page, so
            // the calculator keeps one size as pages come and go. The dots are
            // not drawn here: one fixed set sits over the pager in this space
            // (`fixedPaginationOverlay`), so they stay put while pages slide.
            let paginationSpacing = metrics.pageIndicatorVerticalSpacing
            let paginationReserve = metrics.pageIndicatorHeight + paginationSpacing

            // The iPad's dots sit under the page like the Duo's (#172).
            if usesLandscapeNavigationRail && metrics.mode != .padWide {
                content()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                VStack(spacing: paginationSpacing) {
                    content()
                        .frame(maxWidth: .infinity, alignment: .top)
                        .frame(height: max(0, geometry.size.height - paginationReserve), alignment: .top)

                    Color.clear
                        .frame(height: metrics.pageIndicatorHeight)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
    }

    /// Room kept under the calculator for the page dots. Reserved whether or
    /// not the dots are showing, so adding or closing the last extra page does
    /// not resize the calculator.
    func paginationBottomInset(metrics: IOSLayoutMetrics) -> CGFloat {
        guard metrics.mode == .phonePortrait else {
            return 0
        }

        if metrics.isPadWindow {
            return metrics.pageIndicatorHeight
                + metrics.pageIndicatorVerticalSpacing
                + metrics.sectionSpacing
        }

        if !metrics.usesTitlebarHeader {
            return metrics.pageIndicatorHeight + metrics.sectionSpacing
        }

        return 0
    }

    @ViewBuilder
    func screenBody(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession) -> some View {
        let paginationBottomInset = paginationBottomInset(metrics: metrics)

        switch metrics.mode {
        case .phoneLandscape:
            if metrics.usesInlineLandscapeHistory {
                VStack(spacing: metrics.usesTitlebarHeader ? 6 : 0) {
                    if metrics.usesTitlebarHeader {
                        titlebarHeader(metrics: metrics, screen: screen)
                    }

                    pageContentWithPagination(metrics: metrics) {
                        HStack(spacing: metrics.outerPadding) {
                            landscapeHistoryPane(metrics: metrics, screen: screen)
                                .frame(width: metrics.historyPanelWidth)
                                .frame(maxHeight: .infinity)

                            calculatorSurface(metrics: metrics, screen: screen, paginationBottomInset: paginationBottomInset)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        }
                    }
                }
                .padding(.horizontal, metrics.outerPadding)
                .padding(.top, metrics.topPadding)
                .padding(.bottom, metrics.bottomPadding)
            } else {
                VStack(spacing: metrics.usesTitlebarHeader ? 6 : 0) {
                    if metrics.usesTitlebarHeader {
                        titlebarHeader(metrics: metrics, screen: screen)
                    }

                    pageContentWithPagination(metrics: metrics) {
                        calculatorSurface(metrics: metrics, screen: screen, paginationBottomInset: paginationBottomInset)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                }
                .padding(.horizontal, metrics.outerPadding)
                .padding(.top, metrics.topPadding)
                .padding(.bottom, metrics.bottomPadding)
            }
        case .phonePortrait:
            VStack(spacing: metrics.usesTitlebarHeader ? 6 : 0) {
                if metrics.usesTitlebarHeader {
                    titlebarHeader(metrics: metrics, screen: screen)
                }

                pageContentWithPagination(metrics: metrics) {
                    calculatorSurface(metrics: metrics, screen: screen, paginationBottomInset: paginationBottomInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
            .padding(.leading, metrics.outerLeadingPadding)
            .padding(.trailing, metrics.outerPadding)
            .padding(.top, metrics.topPadding)
            .padding(.bottom, metrics.bottomPadding)
        case .padWide:
            if metrics.usesInlineLandscapeHistory {
                pageContentWithPagination(metrics: metrics) {
                    HStack(spacing: metrics.outerPadding) {
                        landscapeHistoryPane(metrics: metrics, screen: screen)
                            .frame(width: metrics.historyPanelWidth)
                            .frame(maxHeight: .infinity)

                        calculatorSurface(metrics: metrics, screen: screen, paginationBottomInset: paginationBottomInset)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                }
                .padding(.top, metrics.topPadding)
                .padding(.bottom, metrics.bottomPadding)
                .padding(.horizontal, metrics.outerPadding)
            } else {
                pageContentWithPagination(metrics: metrics) {
                    calculatorSurface(metrics: metrics, screen: screen, paginationBottomInset: paginationBottomInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .padding(.top, metrics.topPadding)
                .padding(.bottom, metrics.bottomPadding)
                .padding(.horizontal, metrics.outerPadding)
            }
        }
    }

    static let layoutCoordinateSpace = "EnterCalcLayout"

    /// For the accessibility audit's Settings test only (#145). The iPad's
    /// centred Settings sheet can cut a dimmed key label in half at its
    /// edge, and the audit's text detection reports the visible half as text
    /// with no accessibility element. With this flag nothing is drawn behind
    /// the sheet, so the audit judges the sheet alone. Debug builds only.
    static let auditHidesCalculatorUnderSettingsSheet: Bool = {
#if DEBUG
        ProcessInfo.processInfo.arguments.contains("-AuditHidesCalculatorUnderSettingsSheet")
#else
        false
#endif
    }()

    func calculatorSurface(
        metrics: IOSLayoutMetrics,
        screen: CalculatorScreenSession,
        paginationBottomInset: CGFloat = 0,
        half: DuoHalf? = nil,
        isActivePage: Bool = true
    ) -> some View {
        let palette = self.palette(for: screen)
        return GeometryReader { geometry in
            let scale = metrics.surfaceScaleFactor(for: geometry.size.height)
            let isLandscapeMode = metrics.mode == .phoneLandscape || metrics.mode == .padWide
            let fillsHeightWithoutScaling = metrics.mode == .padWide || (metrics.isPadWindow && metrics.mode == .phonePortrait)
            // Tabletop: the display fills the top half and the keypad the
            // bottom, so the split is the fold and cannot be dragged (#132).
            let isTabletop = metrics.foldPosture == .tabletop
            // The iPad in landscape resizes like the Duo's halves (#172);
            // the phone's landscape layout has no room to.
            let allowsKeypadResize = (!isLandscapeMode || metrics.mode == .padWide) && !isTabletop
            // The Duo's rail takes the header's buttons and its row, for the
            // selected calculator in book position and the only one on the
            // front display (#168).
            let usesTrailingRail = metrics.usesTrailingRail
            let showsInlineLandscapeHeader = !metrics.usesTitlebarHeader && !metrics.usesLandscapeNavigationRail && !usesTrailingRail
            let keypadHeightMultiplier = allowsKeypadResize ? normalizedKeypadHeightMultiplier(for: screen) : 1.0
            let baseKeypadHeight = metrics.keypadHeight
            let baseButtonHeight = metrics.buttonHeight * keypadHeightMultiplier
            // Five key rows plus the action row at a third of a key's height
            // but never under 18 pt (`keypad`), with a gap between each. Keys
            // shrunk by the resize handle would otherwise push the keypad past
            // its room, over the page dots (#168).
            // Measure mode adds the unit row above the action row (#139), the
            // same height, so the keys shrink to make room for it.
            let compactRowCount: CGFloat = screen.viewModel.isMeasurementMode ? 2 : 1
            let baseRowUnits: CGFloat = 5 + compactRowCount / 3.0
            let keypadSpacingUnits: CGFloat = 5 + compactRowCount
            let keypadHeightForButtons = { (buttonHeight: CGFloat) -> CGFloat in
                buttonHeight * 5 + compactRowCount * max(18, buttonHeight / 3) + metrics.gridSpacing * keypadSpacingUnits
            }
            let buttonHeightFitting = { (keypadHeight: CGFloat) -> CGFloat in
                let rows = keypadHeight - metrics.gridSpacing * keypadSpacingUnits
                let withActionRow = rows / baseRowUnits
                return max(0, withActionRow >= 54 ? withActionRow : (rows - 18 * compactRowCount) / 5)
            }
            let baseActualKeypadHeight = keypadHeightForButtons(baseButtonHeight)
            let baseResultAreaHeight = metrics.displayHeight + metrics.memoryHeight + (baseKeypadHeight - baseActualKeypadHeight)
            // The resize handle stands 36 pt tall for the finger (`keypadResizeHandle`).
            // Portrait leaves the keypad slack below, but the iPad's landscape
            // layout fills its height exactly, so the handle's room is counted
            // there or the keypad lands over the page dots (#172).
            let separatorHeight: CGFloat = allowsKeypadResize && metrics.mode == .padWide ? 36 : 10
            let headerHeightContribution = showsInlineLandscapeHeader ? metrics.headerHeight : 0
            let outerSpacingTotal = CGFloat(showsInlineLandscapeHeader ? 2 : 1) * metrics.sectionSpacing
            let verticalPaddingTotal = metrics.contentTopPadding + metrics.contentBottomPadding
            let availableSurfaceHeight = max(
                0,
                geometry.size.height
                    - verticalPaddingTotal
                    - headerHeightContribution
                    - separatorHeight
                    - outerSpacingTotal
                    - paginationBottomInset
            )
            let initialResultAreaHeight = max(0, min(baseResultAreaHeight, availableSurfaceHeight - baseActualKeypadHeight))
            let availableKeypadHeight = max(0, availableSurfaceHeight - initialResultAreaHeight)
            let fittedButtonHeight = buttonHeightFitting(availableKeypadHeight)
            let actualButtonHeight = fillsHeightWithoutScaling
                ? fittedButtonHeight
                : (isLandscapeMode
                    ? min(baseButtonHeight, fittedButtonHeight)
                    : min(baseButtonHeight, fittedButtonHeight))
            let proposedKeypadHeight = keypadHeightForButtons(actualButtonHeight)
            let actualKeypadHeight = min(availableKeypadHeight, proposedKeypadHeight)
            let landscapeDisplayTrim: CGFloat = isLandscapeMode ? 6 : 0
            // The result area takes whatever height the keypad leaves, so capped keys
            // on tall phones don't leave an empty band under the keypad (#134).
            let fittedResultAreaHeight = isLandscapeMode
                ? max(0, availableSurfaceHeight - actualKeypadHeight - landscapeDisplayTrim)
                : max(initialResultAreaHeight, availableSurfaceHeight - actualKeypadHeight)
            // Tabletop: the display ends half the fold gap above the fold; the
            // keypad, after the usual spacing and separator, starts below it.
            let surfaceTop = geometry.frame(in: .named(Self.layoutCoordinateSpace)).minY + metrics.contentTopPadding
                + headerHeightContribution + (showsInlineLandscapeHeader ? metrics.sectionSpacing : 0)
            let tabletopResultAreaHeight = max(0, min(availableSurfaceHeight, metrics.foldLayoutY - IOSLayoutMetrics.foldGap / 2 - surfaceTop))
            let resultAreaHeight = isTabletop ? tabletopResultAreaHeight : fittedResultAreaHeight
            let tabletopKeypadHeight = max(0, availableSurfaceHeight - tabletopResultAreaHeight)
            let keypadButtonHeight = isTabletop
                ? buttonHeightFitting(tabletopKeypadHeight)
                : actualButtonHeight
            let keypadHeight = isTabletop ? tabletopKeypadHeight : actualKeypadHeight

            VStack(spacing: metrics.sectionSpacing) {
                if showsInlineLandscapeHeader {
                    header(metrics: metrics, screen: screen, half: half, isActivePage: isActivePage)
                }
                display(
                    metrics: metrics,
                    screen: screen,
                    half: half,
                    resultAreaHeight: resultAreaHeight,
                    resultAreaWidth: geometry.size.width - metrics.innerHorizontalPadding * 2,
                    // The mode row (mode, VAT, TIP) has the room on iPad in
                    // landscape, where it was the only way to change mode by
                    // touch; the iPhone's landscape display is too short.
                    showsMemoryLabel: metrics.mode != .phoneLandscape
                )
                    .frame(maxWidth: .infinity, minHeight: resultAreaHeight, maxHeight: resultAreaHeight, alignment: .top)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { newFrame in
                        if isLandscapeMode {
                            landscapeDisplayGlobalFrameByScreen[screen.id] = newFrame
                        } else {
                            landscapeDisplayGlobalFrameByScreen.removeValue(forKey: screen.id)
                        }
                    }

                VStack(spacing: 0) {
                    if allowsKeypadResize {
                        keypadResizeHandle(metrics: metrics, screen: screen, height: separatorHeight)
                    } else {
                        Color.clear
                            .frame(maxWidth: .infinity)
                            .frame(height: separatorHeight)
                    }

                    keypad(metrics: metrics, screen: screen, buttonHeight: keypadButtonHeight, half: half)
                        .frame(maxWidth: .infinity, minHeight: keypadHeight, maxHeight: keypadHeight, alignment: .bottom)
                }
                .overlay {
                    if allowsKeypadResize && isResizingKeypadHeight {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                cancelKeypadResize(screen: screen)
                            }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .bottom)
            }
            .padding(.top, metrics.contentTopPadding)
            .padding(.bottom, metrics.contentBottomPadding)
            .padding(.horizontal, metrics.innerHorizontalPadding)
            .background(palette.surface)
            .scaleEffect(scale, anchor: .top)
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 18, coordinateSpace: .global)
                    .onEnded { value in
                        guard shouldOpenRoundingOverlayForSwipe(screen: screen, translation: value.translation, gestureStartLocation: value.startLocation, isUpsideDownPortrait: counterRotatesForUpsideDownPortrait) else { return }
                        toggleOverlay(.rounding)
                    }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .unitRowLayoutAnimation(showing: screen.viewModel.isMeasurementMode, reduceMotion: reduceMotionEnabled)
    }

    func shouldOpenRoundingOverlayForSwipe(screen: CalculatorScreenSession, translation: CGSize, gestureStartLocation: CGPoint = .zero, isUpsideDownPortrait: Bool = false) -> Bool {
        guard !screen.settings.disablesSwipeDownToRound else { return false }
        guard !showSettingsSheet else { return false }
        guard activeOverlay == nil else { return false }
        guard !isResizingKeypadHeight else { return false }

        // Suppress if the gesture started inside the landscape scrollable display area.
        if let displayFrame = landscapeDisplayGlobalFrameByScreen[screen.id],
           displayFrame.contains(gestureStartLocation) {
            return false
        }

        // Use screen-space movement so direction checks stay consistent in iPad landscape.
        let verticalTravel = translation.height
        let horizontalTravel = translation.width
        
        // In upside-down portrait mode, the view is rotated 180 degrees, so swipe directions are inverted.
        // A physical downward swipe becomes negative vertical travel in the rotated coordinate space.
        let threshold: CGFloat = isUpsideDownPortrait ? -36 : 36
        let isValidVerticalTravel = isUpsideDownPortrait ? verticalTravel < threshold : verticalTravel > threshold
        
        guard isValidVerticalTravel else { return false }
        guard abs(verticalTravel) > abs(horizontalTravel) * 1.1 else { return false }
        return true
    }

    func historyButton(
        metrics: IOSLayoutMetrics,
        screen: CalculatorScreenSession,
        half: DuoHalf? = nil,
        buttonSize: CGFloat? = nil,
        iconSize: CGFloat? = nil,
        colours: CalculatorScreenSession? = nil
    ) -> some View {
        let palette = self.palette(for: colours ?? screen)
        let localized = self.localizer(for: screen)
        return Button {
            // Two calculators: the pane is placed by the focused half, so
            // focus this one in the same update, or the pane is laid out
            // over the other half first and slides across (#168).
            if let half { focusHalf(half) }
            toggleOverlay(.history)
        } label: {
            Image(systemName: "clock.arrow.circlepath")
                .font(EnterCalcFont.appFont(size: iconSize ?? metrics.headerIconFontSize))
                .frame(width: buttonSize ?? metrics.headerButtonSize, height: buttonSize ?? metrics.headerButtonSize)
                .foregroundStyle(palette.textPrimary)
        }
        .buttonStyle(IOSPressedButtonStyle(cornerRadius: metrics.headerCornerRadius, overlayColor: palette.headerHover))
        .accessibilityLabel(Text(localized("history.toggle")))
    }

    func roundingButton(
        metrics: IOSLayoutMetrics,
        screen: CalculatorScreenSession,
        half: DuoHalf? = nil,
        buttonSize: CGFloat? = nil,
        iconSize: CGFloat? = nil,
        colours: CalculatorScreenSession? = nil
    ) -> some View {
        let palette = self.palette(for: colours ?? screen)
        let localized = self.localizer(for: screen)
        return Button {
            if let half { focusHalf(half) }
            toggleOverlay(.rounding)
        } label: {
            Image(systemName: "slider.horizontal.below.rectangle")
                .font(EnterCalcFont.appFont(size: iconSize ?? metrics.headerIconFontSize))
                .frame(width: buttonSize ?? metrics.headerButtonSize, height: buttonSize ?? metrics.headerButtonSize)
                .foregroundStyle(palette.textPrimary)
        }
        .buttonStyle(IOSPressedButtonStyle(cornerRadius: metrics.headerCornerRadius, overlayColor: palette.headerHover))
        .accessibilityLabel(Text(localized("rounding.title")))
    }

    @ViewBuilder
    func trailingHeaderButtons(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession) -> some View {
        Spacer(minLength: 0)

        settingsButton(metrics: metrics, screen: screen)

        if metrics.showsHistoryButton {
            historyButton(metrics: metrics, screen: screen)
        }

        if screen.settings.disablesSwipeDownToRound {
            roundingButton(metrics: metrics, screen: screen)
        }

        pageActionButton(metrics: metrics, screen: screen)
    }

    func titlebarHeader(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession) -> some View {
        let palette = self.palette(for: screen)
        return HStack(alignment: .top, spacing: metrics.headerSpacing) {
            if metrics.isPadWindow {
                trailingHeaderButtons(metrics: metrics, screen: screen)
            } else {
                settingsButton(metrics: metrics, screen: screen)
                    .padding(.leading, metrics.titlebarLeadingInset)

                Spacer(minLength: 0)

                if metrics.showsHistoryButton {
                    historyButton(metrics: metrics, screen: screen)
                }

                if screen.settings.disablesSwipeDownToRound {
                    roundingButton(metrics: metrics, screen: screen)
                }

                pageActionButton(metrics: metrics, screen: screen)
            }
        }
        .frame(height: metrics.headerHeight, alignment: .top)
        .background(palette.surface)
        .offset(y: -5)
    }

    func landscapeHistoryPane(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession) -> some View {
        let palette = self.palette(for: screen)
        return IOSHistoryPanel(
            entries: screen.viewModel.history,
            palette: palette,
            metrics: metrics,
            clearFeedbackVersion: historyClearFeedbackVersion(for: screen),
            usesSurfaceBackground: theme(for: screen) == .blue && metrics.usesInlineLandscapeHistory,
            onSelect: { entry in screen.viewModel.reuse(entry) },
            onClear: {
                triggerHistoryClearFeedback(for: screen)
                screen.viewModel.clearHistory()
            },
            onDismiss: { toggleOverlay(.history) },
            onCopyEntry: { entry in copyHistoryEntryResultToPasteboard(entry, from: screen.viewModel) },
            onCopyOperationEntry: { entry in copyHistoryEntryOperationToPasteboard(entry, from: screen.viewModel) },
            presentLine: { [viewModel = screen.viewModel] in viewModel.presentedHistoryLine($1, for: $0) }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    func trailingNewScreenPlaceholder(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession? = nil) -> some View {
        let palette = screen.map { self.palette(for: $0) } ?? self.palette
        return GeometryReader { geometry in
            ZStack {
                palette.surface

                Image(systemName: "plus.square.on.square")
                    .font(EnterCalcFont.appFont(size: metrics.headerIconFontSize * 3.2))
                    .foregroundStyle(palette.textSecondary.opacity(colorScheme == .dark ? 0.12 : 0.10))
                    .offset(x: -geometry.size.width * 0.25)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func header(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession, half: DuoHalf? = nil, isActivePage: Bool = true) -> some View {
        let palette = self.palette(for: screen)
        let showsLandscapeRailControls = metrics.usesLandscapeNavigationRail
        return HStack(alignment: .top, spacing: metrics.headerSpacing) {
            if metrics.isPadWindow {
                trailingHeaderButtons(metrics: metrics, screen: screen)
            } else {
                if !showsLandscapeRailControls {
                    // The gear is UIKit-hosted for its context menu, and one
                    // made for a page outside the Duo's half-width pager was
                    // placed half the safe-area inset off (#168). A page off
                    // screen keeps the gear's space and gets it on arrival.
                    if isActivePage {
                        settingsButton(metrics: metrics, screen: screen, half: half)
                    } else {
                        Color.clear
                            .frame(width: metrics.headerButtonSize, height: metrics.headerButtonSize)
                    }
                }

                Spacer(minLength: 0)

                if metrics.showsHistoryButton {
                    historyButton(metrics: metrics, screen: screen, half: half)
                }

                if screen.settings.disablesSwipeDownToRound {
                    roundingButton(metrics: metrics, screen: screen, half: half)
                }

                if !showsLandscapeRailControls {
                    pageActionButton(metrics: metrics, screen: screen, half: half)
                }
            }
        }
        .frame(height: metrics.headerHeight, alignment: .top)
        .background(palette.surface)
    }

    func display(
        metrics: IOSLayoutMetrics,
        screen: CalculatorScreenSession,
        half: DuoHalf? = nil,
        resultAreaHeight expandedResultAreaHeight: CGFloat,
        resultAreaWidth: CGFloat,
        showsMemoryLabel: Bool
    ) -> some View {
        let palette = self.palette(for: screen)
        let localized = self.localizer(for: screen)
        let isBlueTheme = theme(for: screen) == .blue
        let isDark = isDarkScheme(for: screen)
        // The inactive calculator shows its result in the
        // secondary colour and without the shimmer (#168).
        let isInactive = isInactiveCalculator(half)
        let resultColor = isInactive ? palette.textSecondary : palette.textPrimary
        let displayShape = RoundedRectangle(cornerRadius: metrics.surfaceCornerRadius, style: .continuous)
        let shimmerHardMask = RoundedRectangle(cornerRadius: max(metrics.surfaceCornerRadius - 2.0, 0), style: .continuous)
        let displayBaseColor = isBlueTheme
            ? Color(red: 0.408, green: 0.424, blue: 0.982)
            : palette.buttonOperation
        let shimmerEdgeColor = isBlueTheme
            ? Color(red: 0.900, green: 0.790, blue: 1.0).opacity(0.28)
            : (isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.07))
        let shimmerTailColor = isBlueTheme
            ? Color(red: 0.610, green: 0.545, blue: 1.0).opacity(0.18)
            : (isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.035))
        let shimmerBandColor = isBlueTheme
            ? Color(red: 0.760, green: 0.710, blue: 1.0).opacity(0.21)
            : (isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.06))
        let leadingShimmerStops: [Gradient.Stop] = isDark
            ? [
                .init(color: shimmerEdgeColor, location: 0.0),
                .init(color: shimmerEdgeColor, location: 0.06),
                .init(color: .clear, location: 0.16),
                .init(color: shimmerTailColor, location: 1.0)
            ]
            : [
                .init(color: shimmerEdgeColor.opacity(0.3), location: 0.0),
                .init(color: shimmerEdgeColor, location: 0.035),
                .init(color: .clear, location: 0.14),
                .init(color: shimmerTailColor, location: 1.0)
            ]
        let isLandscapeMode = metrics.mode == .phoneLandscape || metrics.mode == .padWide
        let verticalPaddingTotal = isLandscapeMode ? (metrics.displayVerticalPadding * 2) : metrics.displayVerticalPadding
        // Sized from the room the display has before the Basic label's space is
        // borrowed, which depends on the text, so the size can't feed back on itself.
        let textSizingHeight = expandedResultAreaHeight - (showsMemoryLabel ? metrics.memoryHeight : 0) - verticalPaddingTotal
        let displayTextScale = TextSizePreference(storedValue: storedTextSize).relativeScale ?? displayDynamicTypeScale
        // Above the default text size the result plus one operation line take
        // most of the display, so a wrapped operation would borrow the mode row
        // and hide the mode picker and the VAT and TIP buttons until the user
        // clears. There the operation keeps to the lines that fit and truncates
        // its head instead, and the row is never borrowed.
        let keepsBasicRowReachable = showsMemoryLabel && displayTextScale > 1.01
        let displayFontSizes = metrics.displayFontSizes(
            contentHeight: textSizingHeight,
            contentWidth: resultAreaWidth - metrics.displayHorizontalPadding * 2,
            textScale: displayTextScale
        )
        let resultFontSize = displayFontSizes.result
        let operationLineText = DisplayTextSizing.operationLineText(
            screen.viewModel.presentedOperationLine(screen.viewModel.expressionDisplay)
        )
        let operationMeasuringFont = EnterCalcFont.platformFont(size: displayFontSizes.operation)
        // Shrinks only when one number would not fit on a line (large text,
        // narrow display), so the line wraps between terms instead of inside a
        // number.
        let expressionFontSize = DisplayTextSizing.operationFontSize(
            displayFontSizes.operation,
            fitting: operationLineText,
            width: DisplayTextSizing.operationFitWidth(resultAreaWidth - metrics.displayHorizontalPadding * 2),
            measure: { run in
                ceil((run as NSString).size(withAttributes: [.font: operationMeasuringFont]).width)
            }
        )
        let resultLineHeight = resultFontSize * 1.12
        let measuredOperationHeight = max(
            operationTextHeightByScreen[screen.id] ?? (expressionFontSize * 1.3),
            expressionFontSize * 1.3
        )
        let estimatedPortraitStackHeight = measuredOperationHeight + metrics.displaySpacing + resultLineHeight
        let measuredPortraitStackHeight = max(
            portraitDisplayStackHeightByScreen[screen.id] ?? 0,
            estimatedPortraitStackHeight
        )
        let basePortraitDisplayAreaHeight = expandedResultAreaHeight - (showsMemoryLabel ? metrics.memoryHeight : 0)
        let baseContentHeight = max(1, basePortraitDisplayAreaHeight - verticalPaddingTotal)
        // Whole operation lines that fit above the mode row beside the result,
        // from sizes that don't depend on the text, so it holds still while
        // typing. No limit at the default and smaller text sizes.
        let operationLineLimit: Int? = keepsBasicRowReachable
            ? max(1, Int(((baseContentHeight - metrics.displaySpacing - resultLineHeight)
                / (displayFontSizes.operation * 1.3)).rounded(.down)))
            : nil
        // The portrait text area is centred in the whole display, so it sits
        // half the mode row lower than its own height and its bottom runs over
        // the row. At the default size the result's glyphs clear the row
        // anyway. Larger text fills nearly all of the area and the mode name
        // grows with it, so the result's descenders touched the mode name.
        // There the area moves up just enough that the tallest stack the line
        // limit allows ends at the top of the row. Built from sizes that don't
        // depend on the text, so it holds still while typing.
        let portraitRowClearance: CGFloat = {
            guard keepsBasicRowReachable, !isLandscapeMode, let operationLineLimit else { return 0 }
            let centringShift = metrics.memoryHeight / 2
            let tallestStack = CGFloat(operationLineLimit) * displayFontSizes.operation * 1.3
                + metrics.displaySpacing + resultLineHeight
            return min(centringShift, max(0, centringShift - (baseContentHeight - tallestStack)))
        }()
        let baseOperationOffsetY = operationContentOffsetY(
            totalContentHeight: measuredPortraitStackHeight,
            availableHeight: baseContentHeight
        )
        // At the default size a long expression may still borrow the row while
        // typing; at larger sizes it never does (see above).
        let basicSpaceBorrowed = keepsBasicRowReachable ? 0 : min(
            max(0, -baseOperationOffsetY),
            showsMemoryLabel ? metrics.memoryHeight : 0
        )
        let isBasicSpaceInUse = showsMemoryLabel && basicSpaceBorrowed > 0
        let visibleBasicHeight = isBasicSpaceInUse ? 0 : (showsMemoryLabel ? metrics.memoryHeight : 0)
        let portraitDisplayAreaHeight = expandedResultAreaHeight - visibleBasicHeight
        let contentHeight = max(1, portraitDisplayAreaHeight - verticalPaddingTotal)
        let operationOffsetY = operationContentOffsetY(
            totalContentHeight: measuredPortraitStackHeight,
            availableHeight: contentHeight
        )
        let portraitOperationOffsetY = operationOffsetY
        let basicOpacity = 0.5

        return IOSContextMenuContainer(
            sections: clipboardContextMenuSections(for: screen.viewModel),
            previewStyle: counterRotatesForUpsideDownPortrait ? .hidden : .transformedSource
        ) {
            ZStack {
                displayShape
                    .fill(displayBaseColor)

                if isBlueTheme {
                    displayShape
                        .fill(
                            LinearGradient(
                                stops: [
                                    .init(color: Color(red: 0.830, green: 0.660, blue: 1.0).opacity(0.20), location: 0.0),
                                    .init(color: Color(red: 0.525, green: 0.435, blue: 0.990).opacity(0.16), location: 0.42),
                                    .init(color: Color(red: 0.455, green: 0.620, blue: 1.0).opacity(0.26), location: 1.0)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )

                    GeometryReader { geometry in
                        let size = geometry.size

                        ZStack {
                            Path { path in
                                path.move(to: .zero)
                                path.addLine(to: CGPoint(x: size.width * 0.48, y: 0))
                                path.addLine(to: CGPoint(x: 0, y: size.height * 0.56))
                                path.closeSubpath()
                            }
                            .fill(Color(red: 0.860, green: 0.710, blue: 1.0).opacity(0.19))

                            Path { path in
                                path.move(to: CGPoint(x: size.width * 0.60, y: size.height))
                                path.addLine(to: CGPoint(x: size.width, y: size.height))
                                path.addLine(to: CGPoint(x: size.width, y: size.height * 0.52))
                                path.closeSubpath()
                            }
                            .fill(Color(red: 0.650, green: 0.790, blue: 1.0).opacity(0.22))
                        }
                    }
                    .clipShape(displayShape)
                    .allowsHitTesting(false)

                    displayShape
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                }

                ZStack {
                    displayShape
                        .fill(
                            LinearGradient(
                                stops: leadingShimmerStops,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .scaleEffect(1.0)
                        .modifier(DisplayShimmerTilt(motion: displayShimmerMotion))

                    displayShape
                        .fill(
                            LinearGradient(
                                stops: [
                                    .init(color: Color.white.opacity(0), location: 0.0),
                                    .init(color: shimmerBandColor, location: 0.5),
                                    .init(color: Color.white.opacity(0), location: 1.0)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                            .scaleEffect(1.04)
                        // The intro sweep plays on the new screen alone (#168).
                        .modifier(DisplayShimmerTilt(
                            motion: displayShimmerMotion,
                            xScale: 1.5,
                            yScale: 0.55,
                            rotates: true,
                            fixedAngle: displayShimmerIntroActive && !introAnimationApplies(to: screen) ? displayShimmerBaseAngle() : nil
                        ))
                }
                .compositingGroup()
                .mask { shimmerHardMask }
                .clipShape(shimmerHardMask, style: FillStyle(eoFill: false, antialiased: false))
                .opacity(isInactive ? 0 : 1)
                .allowsHitTesting(false)

                if (flashCopy || copyStreakActive) && copyFlashScreenID == screen.id {
                    GeometryReader { layerGeometry in
                        let streakWidth = max(56, layerGeometry.size.width * 0.22)
                        let copyFlashColor = Color.white
                        let copyFlashOpacity = isDark ? 0.18 : 0.24
                        let copyStreakOpacity = isDark ? 0.45 : 0.62

                        ZStack {
                            if flashCopy {
                                copyFlashColor
                                    .opacity(copyFlashOpacity)
                            }

                            if copyStreakActive {
                                LinearGradient(
                                    stops: [
                                        .init(color: copyFlashColor.opacity(0.0), location: 0.0),
                                        .init(color: copyFlashColor.opacity(copyStreakOpacity), location: 0.28),
                                        .init(color: copyFlashColor.opacity(1.0), location: 0.5),
                                        .init(color: copyFlashColor.opacity(copyStreakOpacity), location: 0.72),
                                        .init(color: copyFlashColor.opacity(0.0), location: 1.0)
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                .frame(width: streakWidth, height: layerGeometry.size.height * 1.6)
                                .rotationEffect(.degrees(-32))
                                .offset(
                                    x: layerGeometry.size.width * copyStreakTravel,
                                    y: layerGeometry.size.height * copyStreakTravel
                                )
                                .blendMode(.screen)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipShape(displayShape)
                    }
                    .allowsHitTesting(false)
                }

                VStack(spacing: 0) {
                    let scrollResetTrigger = landscapeDisplayScrollResetTriggerByScreen[screen.id, default: 0]
                    
                    if isLandscapeMode {
                        ScrollViewReader { scrollProxy in
                            ScrollView(.vertical, showsIndicators: false) {
                                VStack(alignment: .trailing, spacing: metrics.displaySpacing) {
                                    DisplayRichText.text(
                                        operationLineText,
                                        styled: screen.viewModel.isMeasurementMode && !screen.viewModel.isErrorState,
                                        fontSize: expressionFontSize,
                                        unitScale: DisplayRichText.operationUnitScale
                                    )
                                        .font(EnterCalcFont.appFont(size: expressionFontSize))
                                        .repeatingDecimalBars()
                                        .foregroundStyle(palette.textSecondary)
                                        .frame(maxWidth: .infinity, alignment: .trailing)
                                        .multilineTextAlignment(.trailing)
                                        .lineLimit(nil)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .background(
                                            GeometryReader { operationGeometry in
                                                Color.clear
                                                    .onAppear {
                                                        updateOperationTextHeight(operationGeometry.size.height, for: screen.id)
                                                    }
                                                    .onChange(of: operationGeometry.size.height) { _, newHeight in
                                                        updateOperationTextHeight(newHeight, for: screen.id)
                                                    }
                                            }
                                        )

                                    if screen.viewModel.canDirectlyEditDisplay {
                                        EditableDisplayResultText(
                                            text: screen.viewModel.display,
                                            fontSize: resultFontSize,
                                            foregroundColor: resultColor,
                                            minScaleFactor: 0.22,
                                            caretBoundaryIndex: screen.viewModel.displayEditCaretBoundaryIndex,
                                            caretColor: resultColor,
                                            onTapBoundary: { boundaryIndex in
                                                screen.viewModel.setDisplayEditCursor(displayBoundaryIndex: boundaryIndex)
                                            }
                                        )
                                        .frame(maxWidth: .infinity, minHeight: resultLineHeight, maxHeight: resultLineHeight, alignment: .trailing)
                                        .id("resultDisplayLine")
                                    } else {
                                        DisplayRichText.text(
                                            screen.viewModel.display,
                                            styled: screen.viewModel.isMeasurementMode && !screen.viewModel.isErrorState,
                                            fontSize: resultFontSize,
                                            unitScale: DisplayRichText.unitScale
                                        )
                                            .font(EnterCalcFont.appFont(size: resultFontSize))
                                            .foregroundStyle(resultColor)
                                            .frame(maxWidth: .infinity, minHeight: resultLineHeight, maxHeight: resultLineHeight, alignment: .trailing)
                                            .lineLimit(1)
                                            .allowsTightening(true)
                                            .minimumScaleFactor(0.22)
                                            .id("resultDisplayLine")
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .topTrailing)
                                .padding(.horizontal, metrics.displayHorizontalPadding)
                                .padding(.vertical, metrics.displayVerticalPadding)
                            }
                            .defaultScrollAnchor(.bottom)
                            .onChange(of: scrollResetTrigger) { _, _ in
                                var transaction = Transaction()
                                transaction.disablesAnimations = true
                                withTransaction(transaction) {
                                    scrollProxy.scrollTo("resultDisplayLine", anchor: .bottom)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: contentHeight, alignment: .topTrailing)
                        .clipped()
                    } else {
                        ZStack(alignment: .bottomLeading) {
                            VStack(alignment: .trailing, spacing: metrics.displaySpacing) {
                                DisplayRichText.text(
                                    operationLineText,
                                    styled: screen.viewModel.isMeasurementMode && !screen.viewModel.isErrorState,
                                    fontSize: expressionFontSize,
                                    unitScale: DisplayRichText.operationUnitScale
                                )
                                    .font(EnterCalcFont.appFont(size: expressionFontSize))
                                    .repeatingDecimalBars()
                                    .foregroundStyle(palette.textSecondary)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                                    .multilineTextAlignment(.trailing)
                                    .lineLimit(operationLineLimit)
                                    // Keeps the newest part of the operation in view.
                                    .truncationMode(operationLineLimit == nil ? .tail : .head)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .background(
                                        GeometryReader { operationGeometry in
                                            Color.clear
                                                .onAppear {
                                                    updateOperationTextHeight(operationGeometry.size.height, for: screen.id)
                                                }
                                                .onChange(of: operationGeometry.size.height) { _, newHeight in
                                                    updateOperationTextHeight(newHeight, for: screen.id)
                                                }
                                        }
                                    )

                                if screen.viewModel.canDirectlyEditDisplay {
                                    EditableDisplayResultText(
                                        text: screen.viewModel.display,
                                        fontSize: resultFontSize,
                                        foregroundColor: resultColor,
                                        minScaleFactor: 0.22,
                                        caretBoundaryIndex: screen.viewModel.displayEditCaretBoundaryIndex,
                                        caretColor: resultColor,
                                        onTapBoundary: { boundaryIndex in
                                            screen.viewModel.setDisplayEditCursor(displayBoundaryIndex: boundaryIndex)
                                        }
                                    )
                                    .frame(maxWidth: .infinity, minHeight: resultLineHeight, maxHeight: resultLineHeight, alignment: .trailing)
                                } else {
                                    DisplayRichText.text(
                                        screen.viewModel.display,
                                        styled: screen.viewModel.isMeasurementMode && !screen.viewModel.isErrorState,
                                        fontSize: resultFontSize,
                                        unitScale: DisplayRichText.unitScale
                                    )
                                        .font(EnterCalcFont.appFont(size: resultFontSize))
                                        .foregroundStyle(resultColor)
                                        .frame(maxWidth: .infinity, minHeight: resultLineHeight, maxHeight: resultLineHeight, alignment: .trailing)
                                        .lineLimit(1)
                                        .allowsTightening(true)
                                        .minimumScaleFactor(0.22)
                                }
                            }
                            .background(
                                GeometryReader { stackGeometry in
                                    Color.clear
                                        .onAppear {
                                            updatePortraitDisplayStackHeight(stackGeometry.size.height, for: screen.id)
                                        }
                                        .onChange(of: stackGeometry.size.height) { _, newHeight in
                                            updatePortraitDisplayStackHeight(newHeight, for: screen.id)
                                        }
                                }
                            )
                            .offset(y: portraitOperationOffsetY)
                            .frame(
                                maxWidth: .infinity,
                                maxHeight: contentHeight,
                                alignment: .topTrailing
                            )
                            .padding(.horizontal, metrics.displayHorizontalPadding)
                            .padding(.top, metrics.displayVerticalPadding)
                            .padding(.bottom, 0)
                            .frame(
                                maxWidth: .infinity,
                                minHeight: portraitDisplayAreaHeight,
                                maxHeight: portraitDisplayAreaHeight,
                                alignment: .top
                            )
                            .clipped()
                        }
                        // Moves the clipped area as well, so the text is not
                        // cut. 0 at the default and smaller text sizes.
                        .offset(y: -portraitRowClearance)
                    }

                }
                // One VoiceOver element for the operation line and the result
                // (#145). The mode picker and the VAT and TIP buttons sit in an
                // overlay outside it and stay separate elements.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(localized(DisplaySpeech.labelKey)))
                .accessibilityValue(Text(DisplaySpeech.value(for: screen.viewModel.displaySpeechState, localize: localized)))
                .accessibilityHint(Text(localized(DisplaySpeech.hintKey)))
                .accessibilityAddTraits(.updatesFrequently)
                .accessibilityAction {
                    copyDisplayToPasteboardWithFlash(from: screen.viewModel)
                }
                .accessibilityAction(named: Text(localized("history.copyOperation"))) {
                    copyCurrentOperationToPasteboard(from: screen.viewModel)
                }
            }
            .frame(maxWidth: .infinity, minHeight: expandedResultAreaHeight, maxHeight: expandedResultAreaHeight, alignment: .top)
            .mask { displayShape }
            .clipShape(displayShape, style: FillStyle(eoFill: false, antialiased: false))
            .clipped()
            .overlay(alignment: .bottomLeading) {
                if showsMemoryLabel {
                    memoryControls(
                        metrics: metrics,
                        screen: screen,
                        opacity: basicOpacity
                    )
                    .opacity(isBasicSpaceInUse ? 0 : 1)
                    .animation(reduceMotionEnabled ? nil : .easeInOut(duration: 0.5), value: isBasicSpaceInUse)
                    // The mode picker and the VAT and TIP buttons take taps;
                    // the empty rest of the row lets them through, so tapping
                    // the display still copies. A fully faded row is never
                    // tappable.
                    .allowsHitTesting(!isBasicSpaceInUse)
                }
            }
            .overlay(alignment: .top) {
                if metrics.mode == .phonePortrait && counterRotatesForUpsideDownPortrait {
                    copyToastBubble
                        .padding(.top, -15)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .opacity(showCopyToast ? 1 : 0)
                        .animation(reduceMotionEnabled ? nil : (showCopyToast ? .easeOut(duration: 0.18) : .easeOut(duration: 0.5)), value: showCopyToast)
                }
            }
            .contentShape(displayShape)
            .onTapGesture {
                if screen.viewModel.isDirectlyEditingDisplay {
                    screen.viewModel.clearDisplayEditCursor()
                    return
                }
                copyDisplayToPasteboardWithFlash(from: screen.viewModel)
            }
        }
    }

    /// Compact outlined pill, deliberately unlike a keypad key: it opens a tool
    /// rather than entering anything.
    func currencyToolButton(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession, titleKey: String, pane: IOSOverlayPane, opacity: Double) -> some View {
        let palette = self.palette(for: screen)
        let localized = self.localizer(for: screen)
        let isActive = activeOverlay == pane
        return Button {
            toggleOverlay(pane)
        } label: {
            Text(localized(titleKey))
                .font(EnterCalcFont.appFont(size: metrics.memoryFontSize))
                // An open panel's pill is inverted (filled with the text colour)
                // rather than tinted blue, which was hard to read on the display.
                .foregroundStyle((isActive ? palette.surface : palette.textPrimary).opacity(opacity))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(isActive ? palette.textPrimary.opacity(opacity) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(
                            (isActive ? palette.textPrimary : palette.textSecondary).opacity(isActive ? opacity : opacity * 0.7),
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
    }

    /// Decimals for amounts in the active currency: 2 for most, 0 for the yen.
    var currencyFractionDigits: Int {
        CurrencyCatalog.fractionDigits(forSymbol: activeScreen.viewModel.activeCurrencySymbol ?? "")
    }

    /// The operation line left behind after a tool writes its result, so the
    /// display says where the number came from.
    func vatSummary() -> String {
        let viewModel = activeScreen.viewModel
        return viewModel.toolOperationLine(
            base: viewModel.toolBase(for: .vat),
            label: localized("currency.vat.short"),
            rate: vatRate,
            isRemoving: vatRemovesTax
        )
    }

    func tipSummary() -> String {
        let viewModel = activeScreen.viewModel
        return viewModel.toolOperationLine(base: viewModel.toolBase(for: .tip), label: localized("currency.tip.short"), rate: tipRate)
    }

    /// Leaving currency mode takes the tools with it, so a panel is never left
    /// open over a calculator that is no longer in currency mode.
    func dismissCurrencyToolsIfNeeded() {
        if activeOverlay == .unit, !activeScreen.viewModel.isMeasurementMode {
            dismissActiveOverlay()
            return
        }
        guard activeScreen.viewModel.activeCurrencySymbol == nil else { return }
        guard activeOverlay == .vat || activeOverlay == .tip else { return }
        dismissActiveOverlay()
    }

    // The mode name follows the text size (#148), held inside its row so the
    // display's layout doesn't move. The VAT and TIP buttons keep their size.
    func modeLabelFontSize(metrics: IOSLayoutMetrics) -> CGFloat {
        let scale = TextSizePreference(storedValue: storedTextSize).relativeScale ?? modeLabelDynamicTypeScale
        return min(metrics.memoryFontSize * scale, metrics.memoryHeight * 0.85)
    }

    /// The mode name, as a native menu of every mode with the current one
    /// checked (#142). It is the only part of its row that takes a tap, so
    /// tapping the rest of the display still copies the result.
    func modePicker(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession, opacity: Double) -> some View {
        let palette = self.palette(for: screen)
        let localized = self.localizer(for: screen)
        let current = CalculatorMode.current(for: screen.viewModel)
        let fontSize = modeLabelFontSize(metrics: metrics)
        return Menu {
            // One checkmark item per mode. (An inline Picker's title is an
            // extra menu item, so VoiceOver counted three options, #145.)
            ForEach(CalculatorMode.allCases) { mode in
                Toggle(isOn: Binding(get: { current == mode }, set: { _ in selectMode(mode, on: screen) })) {
                    Label { Text(localized(mode.localizationKey)) } icon: { mode.image }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(localized(current.localizationKey))
                    .font(EnterCalcFont.appFont(size: fontSize))
                    .lineLimit(1)
                    .contentTransition(.opacity)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: fontSize * 0.55, weight: .semibold))
            }
            .foregroundStyle(palette.textPrimary.opacity(opacity))
            .modeControlsAnimation(value: current)
            .frame(minHeight: metrics.memoryHeight)
            // Meets the 44pt target without growing the row.
            .contentShape(Rectangle().inset(by: -max(0, (44 - metrics.memoryHeight) / 2)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(localized("calculator.mode.menu")))
        .accessibilityValue(Text(localized(current.localizationKey)))
        .accessibilityHint(Text(localized("calculator.mode.picker.hint")))
    }

    func selectMode(_ mode: CalculatorMode, on screen: CalculatorScreenSession) {
        guard CalculatorMode.current(for: screen.viewModel) != mode else { return }
        triggerActionFeedback()
        withAnimation(ModeControlsTransition.animation) {
            mode.select(on: screen.viewModel, currencySymbol: screen.settings.currencySymbol)
        }
        // "Now in Currency mode" (#145).
        VoiceOver.announce(String(format: localized("a11y.announce.mode"), localized(mode.localizationKey)))
    }

    /// Whether a pane or the function-key chooser is over the calculator with
    /// its dimmed background, so nothing behind can be pressed. A chooser
    /// opened by a hold counts only once the finger has lifted: disabling the
    /// calculator under the finger cancelled the key's gesture, so the lift
    /// never reached the chooser, which stayed waiting for a drag and took no
    /// taps (#168).
    func isCalculatorCovered(metrics: IOSLayoutMetrics) -> Bool {
        (functionChooser != nil && functionChooser?.dragLocation == nil) || showsOverlayScrim(metrics: metrics)
    }

    /// "Round Result closed", for VoiceOver when a pane closes.
    func paneClosed(_ titleKey: String) -> String {
        String(format: localized("a11y.pane.closed"), localized(titleKey))
    }

    func memoryControls(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession, opacity: Double) -> some View {
        let showsCurrencyTools = screen.viewModel.activeCurrencySymbol != nil
        let showsMeasurementTools = screen.viewModel.isMeasurementMode
        return HStack(spacing: 8) {
            modePicker(metrics: metrics, screen: screen, opacity: opacity)

            Spacer(minLength: 4)

            ZStack(alignment: .trailing) {
                HStack(spacing: 8) {
                    currencyToolButton(metrics: metrics, screen: screen, titleKey: "currency.vat.short", pane: .vat, opacity: opacity)
                    currencyToolButton(metrics: metrics, screen: screen, titleKey: "currency.tip.short", pane: .tip, opacity: opacity)
                }
                .modeControl(visible: showsCurrencyTools)

                // Measure mode's one control: the result unit (#139).
                currencyToolButton(metrics: metrics, screen: screen, titleKey: "measure.unit.short", pane: .unit, opacity: opacity)
                    .modeControl(visible: showsMeasurementTools)
            }
        }
            .frame(maxWidth: .infinity, minHeight: metrics.memoryHeight, maxHeight: metrics.memoryHeight, alignment: .leading)
            .padding(.horizontal, metrics.displayHorizontalPadding)
            .clipped()
    }

    func updateOperationTextHeight(_ height: CGFloat, for screenID: UUID) {
        let normalizedHeight = max(0, height)
        let previousHeight = operationTextHeightByScreen[screenID] ?? 0
        guard abs(previousHeight - normalizedHeight) > 0.5 else { return }
        operationTextHeightByScreen[screenID] = normalizedHeight
    }

    func updatePortraitDisplayStackHeight(_ height: CGFloat, for screenID: UUID) {
        let normalizedHeight = max(0, height)
        let previousHeight = portraitDisplayStackHeightByScreen[screenID] ?? 0
        guard abs(previousHeight - normalizedHeight) > 0.5 else { return }
        portraitDisplayStackHeightByScreen[screenID] = normalizedHeight
    }

    func operationContentOffsetY(
        totalContentHeight: CGFloat,
        availableHeight: CGFloat
    ) -> CGFloat {
        min(0, availableHeight - totalContentHeight)
    }

    func copyDisplayToPasteboardWithFlash(from viewModel: CalculatorViewModel) {
        copyFlashScreenID = screenStore.screens.first { $0.viewModel === viewModel }?.id
        viewModel.clearDisplayEditCursor()
        viewModel.copyToPasteboard()
        triggerActionFeedback(emphasized: true)
        showCopiedToast()
        announceForVoiceOver(localized("copy.copied"))

        guard !reduceMotionEnabled else {
            flashCopy = false
            copyStreakActive = false
            return
        }

        copyStreakTravel = 1.35
        copyStreakActive = true
        withAnimation(.linear(duration: 0.085)) {
            copyStreakTravel = -1.35
        }

        withAnimation(.easeOut(duration: 0.1)) {
            flashCopy = true
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            withAnimation(.easeOut(duration: 0.1)) {
                flashCopy = false
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
            copyStreakActive = false
        }
    }

    /// Announces what a key press did to the display, for VoiceOver users whose
    /// focus stays on the key: the result after Enter, an error, or "Cleared"
    /// after AC (#145). Typing is not announced; the key already said it.
    func announceDisplayChange(from before: DisplaySpeech.State, on screen: CalculatorScreenSession) {
        guard UIAccessibility.isVoiceOverRunning,
              let announcement = DisplaySpeech.announcement(
                  from: before,
                  to: screen.viewModel.displaySpeechState,
                  localize: localized
              ) else {
            return
        }
        announceForVoiceOver(DisplaySpeech.text(for: announcement, localize: localized))
    }

    /// Queued behind whatever VoiceOver is saying (the key's own label), so it
    /// is not cut off.
    func announceForVoiceOver(_ text: String) {
        guard UIAccessibility.isVoiceOverRunning else { return }
        let message = NSAttributedString(
            string: text,
            attributes: [.accessibilitySpeechQueueAnnouncement: true]
        )
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    func copyCurrentResultToPasteboard(from viewModel: CalculatorViewModel) {
        viewModel.clearDisplayEditCursor()
        viewModel.copyToPasteboard()
        triggerActionFeedback()
        showCopiedToast()
    }

    func copyCurrentOperationToPasteboard(from viewModel: CalculatorViewModel) {
        guard viewModel.hasOperationToCopy else { return }
        viewModel.clearDisplayEditCursor()
        viewModel.copyOperationToPasteboard()
        triggerActionFeedback()
        showCopiedToast()
    }

    func pasteFromPasteboard(into viewModel: CalculatorViewModel) {
        viewModel.pasteFromPasteboard()
        triggerActionFeedback()
    }

    func copyHistoryEntryResultToPasteboard(_ entry: HistoryEntry, from viewModel: CalculatorViewModel) {
        viewModel.clearDisplayEditCursor()
        viewModel.copyResultToPasteboard(entry)
        triggerActionFeedback()
        showCopiedToast()
    }

    func copyHistoryEntryOperationToPasteboard(_ entry: HistoryEntry, from viewModel: CalculatorViewModel) {
        viewModel.clearDisplayEditCursor()
        viewModel.copyOperationToPasteboard(entry)
        triggerActionFeedback()
        showCopiedToast()
    }

    func showCopiedToast() {
        copyToastDismissWorkItem?.cancel()

        if !showCopyToast {
            animateIfAllowed(.easeOut(duration: 0.18)) {
                showCopyToast = true
            }
        }

        let dismissWorkItem = DispatchWorkItem {
            animateIfAllowed(.easeOut(duration: 0.5)) {
                showCopyToast = false
            }
            copyToastDismissWorkItem = nil
        }

        copyToastDismissWorkItem = dismissWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: dismissWorkItem)
    }

    @ViewBuilder
    func copyToastOverlay(metrics: IOSLayoutMetrics, safeAreaInsets: EdgeInsets) -> some View {
        let topInset = safeAreaInsets.top
        let toast = copyToastBubble

        if metrics.mode == .phonePortrait {
            toast
                .frame(maxWidth: .infinity)
                .frame(height: metrics.headerHeight, alignment: .center)
                .padding(.top, max(0, topInset - 15))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                toast
                .padding(.top, topInset + 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
    }

    var copyToastBubble: some View {
        Text(localized("copy.copied"))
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

    func triggerActionFeedback() {
        triggerActionFeedback(emphasized: false)
    }

    func triggerKeyPressFeedback(for kind: IOSCalcButton.Kind) {
#if canImport(UIKit)
        if kind == .equals {
            CalculatorButtonSound.playEnterClick()
        }

        guard !actionHapticsDisabled() else {
            return
        }

        IOSActionHaptics.performKeyPress(isEnterKey: kind == .equals)
#endif
    }

    func triggerActionFeedback(emphasized: Bool) {
#if canImport(UIKit)
        guard !actionHapticsDisabled() else {
            return
        }

        IOSActionHaptics.perform(emphasized: emphasized)
#endif
    }

    func playEnterButtonSoundIfEnabled() {
        guard !activeScreen.settings.disablesButtonSound else {
            return
        }

        CalculatorButtonSound.playEnterClick()
    }

    // Called on every change to the active page's calculator. Asks for a
    // review only after a completed calculation, and only once the
    // calculator has then sat untouched for `idleSecondsBeforeAsking`, so the
    // prompt lands in the pause after a run of sums rather than interrupting
    // one. Never over Settings or a pane, never in the background, and never
    // right after an error. The gate is a few comparisons on the key-press
    // path; everything else happens when the wait ends.
    func requestReviewIfEarned(for screen: CalculatorScreenSession) {
        let tracker = ReviewPromptTracker.shared
        let finishedCalculation = tracker.recordCompletedCalculations(
            screen.viewModel.completedCalculationCount,
            forPage: screen.id
        )
        guard finishedCalculation,
              activeOverlay == nil,
              !showSettingsSheet,
              functionChooser == nil,
              tracker.shouldRequestReview(lastResultWasError: screen.viewModel.isErrorState) else {
            // Any other change means the person is still busy, so a wait
            // from an earlier calculation ends without asking.
            ReviewPromptIdleWait.shared.cancel(ifChangedFrom: screen.viewModel.reviewPromptIdleSnapshot)
            return
        }

        let viewModel = screen.viewModel
        let snapshot = viewModel.reviewPromptIdleSnapshot
        ReviewPromptIdleWait.shared.start(
            from: snapshot,
            isStillIdle: {
                viewModel.reviewPromptIdleSnapshot == snapshot
                    && activeScreen.id == screen.id
                    && activeOverlay == nil
                    && !showSettingsSheet
                    && functionChooser == nil
                    && isApplicationActive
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

    /// Changes whenever Settings, a pane or the function-key chooser opens or
    /// closes, or the page changes, any of which ends a pending review wait.
    private var reviewPromptInterruptionKey: String {
        "\(activeScreen.id)|\(activeOverlay == nil)|\(showSettingsSheet)|\(functionChooser == nil)"
    }

    private var isApplicationActive: Bool {
#if canImport(UIKit)
        UIApplication.shared.applicationState == .active
#else
        true
#endif
    }

    func prepareActionFeedbackGenerators() {
#if canImport(UIKit)
        IOSActionHaptics.keyPressImpact.prepare()
        IOSActionHaptics.lightImpact.prepare()
        IOSActionHaptics.mediumImpact.prepare()
        IOSActionHaptics.successNotification.prepare()
#endif
    }

    func clipboardContextMenuSections(
        for viewModel: CalculatorViewModel,
        settingsTitleKey: String = "settings.title",
        includeSettingsAction: Bool = false
    ) -> [IOSContextMenuSection] {
        var sections = [
            IOSContextMenuSection(actions: [
                IOSContextMenuAction(
                    title: localized("copy"),
                    systemImage: "doc.on.doc",
                    handler: { copyCurrentResultToPasteboard(from: viewModel) }
                ),
                IOSContextMenuAction(
                    title: localized("history.copyOperation"),
                    systemImage: "doc.on.doc",
                    isDisabled: !viewModel.hasOperationToCopy,
                    handler: { copyCurrentOperationToPasteboard(from: viewModel) }
                ),
                IOSContextMenuAction(
                    title: localized("paste"),
                    systemImage: "doc.on.clipboard",
                    handler: { pasteFromPasteboard(into: viewModel) }
                )
            ])
        ]

        if includeSettingsAction {
            sections.append(
                IOSContextMenuSection(actions: [
                    IOSContextMenuAction(
                        title: localized(settingsTitleKey),
                        systemImage: "gearshape",
                        handler: { openSettings() }
                    )
                ])
            )
        }

        return sections
    }

    func keypad(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession, buttonHeight: CGFloat, half: DuoHalf? = nil) -> some View {
        let palette = self.palette(for: screen)
        let localized = self.localizer(for: screen)
        let slots = CalculatorFunctionSlot.actionRowSlots
        let actionColumns = Array(repeating: GridItem(.flexible(), spacing: metrics.gridSpacing), count: max(slots.count, 1))
        let isLandscapeMode = metrics.mode == .phoneLandscape || metrics.mode == .padWide
        let compactActionHeight = max(18, buttonHeight / 3)
        let assignments = functionKeyAssignments(for: screen)

        return VStack(spacing: metrics.gridSpacing) {
            // Measure mode's unit row (#139): six keys in the accent colour,
            // each attaching its unit to the value being typed. Hold one to
            // choose another unit, as with the action row below it.
            if screen.viewModel.isMeasurementMode {
                LazyVGrid(columns: actionColumns, spacing: metrics.gridSpacing) {
                    // Keyed by language so the labels (`in`, `pulg`) follow a
                    // language change straight away.
                    ForEach(CalculatorFunctionSlot.unitRowSlots.map { UnitRowKey(slot: $0, language: screen.settings.languageCode) }, id: \.self) { key in
                        let slot = key.slot
                        let function = assignments[slot]
                        IOSCompactActionButton(
                            button: IOSActionRowButton(slot: slot, function: function),
                            accessibilityLabel: functionKeyLabel(function),
                            currencySymbol: screen.settings.currencySymbol,
                            changeActionName: localized("functionKey.change"),
                            holdHint: localized("functionKey.hint"),
                            palette: palette,
                            height: compactActionHeight,
                            reduceMotionEnabled: reduceMotionEnabled,
                            isConfigurable: true,
                            isAccent: true,
                            pressFeedback: triggerActionFeedback,
                            action: {
                                if let half { focusHalf(half) }
                                performFunction(function, on: screen)
                            },
                            onChooserOpen: { slot, anchor, dragging in
                                openFunctionChooser(for: slot, anchor: anchor, dragging: dragging)
                            },
                            onChooserDrag: { updateFunctionChooserDrag($0) },
                            onChooserRelease: { releaseFunctionChooser() }
                        )
                    }
                }
                .transition(UnitRowTransition.row(reduceMotion: reduceMotionEnabled))
            }

            LazyVGrid(columns: actionColumns, spacing: metrics.gridSpacing) {
                ForEach(slots) { slot in
                    let function = assignments[slot]
                    IOSCompactActionButton(
                        button: IOSActionRowButton(slot: slot, function: function),
                        accessibilityLabel: functionKeyLabel(function),
                        currencySymbol: screen.settings.currencySymbol,
                        changeActionName: localized("functionKey.change"),
                        holdHint: localized("functionKey.hint"),
                        palette: palette,
                        height: compactActionHeight,
                        reduceMotionEnabled: reduceMotionEnabled,
                        isConfigurable: true,
                        isHighlighted: isModeKeyLit(function, on: screen),
                        pressFeedback: triggerActionFeedback,
                        action: {
                            if let half { focusHalf(half) }
                            performFunction(function, on: screen)
                            if isLandscapeMode {
                                resetLandscapeDisplayScroll(for: screen)
                            }
                        },
                        onChooserOpen: { slot, anchor, dragging in
                            openFunctionChooser(for: slot, anchor: anchor, dragging: dragging)
                        },
                        onChooserDrag: { updateFunctionChooserDrag($0) },
                        onChooserRelease: { releaseFunctionChooser() }
                    )
                }
            }
            .padding(.bottom, metrics.gridSpacing)

            GeometryReader { keypadGeometry in
                let spacing = metrics.gridSpacing
                let cellWidth = max(0, (keypadGeometry.size.width - spacing * 3) / 4)
                let rows = basicRows(for: screen)

                VStack(spacing: spacing) {
                    ForEach(rows.indices, id: \.self) { rowIndex in
                        let row = rows[rowIndex]
                        HStack(spacing: spacing) {
                            ForEach(row.indices, id: \.self) { buttonIndex in
                                let button = row[buttonIndex]
                                IOSKeypadButton(
                                    button: button,
                                    palette: palette,
                                    metrics: metrics,
                                    buttonHeight: buttonHeight,
                                    pressFeedback: triggerKeyPressFeedback,
                                    action: {
                                        // A key pressed through VoiceOver
                                        // never passed the half's touch
                                        // gesture, so select the half here
                                        // before the panes it may open (#168).
                                        if let half { focusHalf(half) }
                                        ReviewPromptIdleWait.shared.noteInput()
                                        let speechBefore = screen.viewModel.displaySpeechState
                                        // Only the calculation is timed, so the
                                        // scroll reset below does not count
                                        // towards `keypad result`.
                                        InputLatencySignpost.measuring(InputLatencySignpost.resultInterval) {
                                            if let function = button.function {
                                                performFunction(function, on: screen)
                                            } else {
                                                button.action(screen.viewModel)
                                            }
                                        }
                                        if isLandscapeMode {
                                            resetLandscapeDisplayScroll(for: screen)
                                        }
                                        // Function keys announce themselves in
                                        // `performFunction`.
                                        if button.function == nil {
                                            announceDisplayChange(from: speechBefore, on: screen)
                                        }
                                    },
                                    reduceMotionEnabled: reduceMotionEnabled,
                                    isConfigurable: button.slot != nil,
                                    changeActionName: localized("functionKey.change"),
                                    holdHint: localized("functionKey.hint"),
                                    onChooserOpen: { slot, anchor, dragging in
                                        openFunctionChooser(for: slot, anchor: anchor, dragging: dragging)
                                    },
                                    onChooserDrag: { updateFunctionChooserDrag($0) },
                                    onChooserRelease: { releaseFunctionChooser() },
                                    operatorRevealProgress: introAnimationApplies(to: screen) ? operatorRevealProgress : 4.0,
                                    operatorAnimFadeOpacity: introAnimationApplies(to: screen) ? operatorAnimFadeOpacity : 0.0,
                                    isHighlighted: button.function.map { isModeKeyLit($0, on: screen) } ?? false
                                )
                                .frame(width: cellWidth * CGFloat(button.columnSpan) + spacing * CGFloat(button.columnSpan - 1))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .frame(maxWidth: .infinity, alignment: .bottom)
    }

    func resetLandscapeDisplayScroll(for screen: CalculatorScreenSession) {
        landscapeDisplayScrollResetTriggerByScreen[screen.id, default: 0] += 1
    }

    func keypadResizeHandle(metrics: IOSLayoutMetrics, screen: CalculatorScreenSession, height: CGFloat) -> some View {
        let palette = self.palette(for: screen)
        let localized = self.localizer(for: screen)
        let isActive = isResizingKeypadHeight
        let handleColor = palette.textSecondary.opacity(isDarkScheme(for: screen) ? 0.31 : 0.225)
        let lineColor = handleColor
        let handleBackground = palette.surface
        let verticalCenterOffset = -metrics.sectionSpacing / 2
        let dragGesture = DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                if !isResizingKeypadHeight {
                    keypadResizeGestureStartMultiplier = normalizedKeypadHeightMultiplier(for: screen)
                    isResizingKeypadHeight = true
                    let startYText = String(format: "%.1f", value.startLocation.y)
                    DebugLog.emit("UI", "Keypad resize began screen:\(screen.id) home:\(screen.isHomeScreen) startMultiplier:\(keypadResizeGestureStartMultiplier) startY:\(startYText)")
                }

                let totalHeight = max(metrics.keypadHeight + metrics.displayHeight, 1)
                let verticalTranslation = verticalLockedTranslation(value)
                // In upside-down portrait mode, the view is rotated 180 degrees, so gesture translations are inverted.
                // We need to invert the delta calculation to maintain consistent resize behavior.
                var delta = Double(verticalTranslation / totalHeight)
                if counterRotatesForUpsideDownPortrait && metrics.mode == .phonePortrait {
                    delta = -delta
                }
                let newMultiplier = clamp(keypadResizeGestureStartMultiplier - delta, to: 0.5...1.0)
                let translationText = String(format: "%.1f", verticalTranslation)
                let deltaText = String(format: "%.3f", delta)
                let multiplierText = String(format: "%.3f", newMultiplier)
                DebugLog.emit("UI", "Keypad resize changed screen:\(screen.id) translationY:\(translationText) delta:\(deltaText) multiplier:\(multiplierText)")
                updateSettings(of: screen) { $0.keypadHeightMultiplier = newMultiplier }
            }
            .onEnded { _ in
                let finalMultiplierText = String(format: "%.3f", normalizedKeypadHeightMultiplier(for: screen))
                DebugLog.emit("UI", "Keypad resize ended screen:\(screen.id) finalMultiplier:\(finalMultiplierText)")
                isResizingKeypadHeight = false
            }

        let resizeReferenceHeight = max(metrics.keypadHeight + metrics.displayHeight, 1)

        return ZStack {
            RoundedRectangle(cornerRadius: 0.5, style: .continuous)
                .fill(lineColor)
                .frame(height: isActive ? 2 : 1)
                .padding(.horizontal, metrics.outerPadding + 24)

            Image(systemName: "arrow.up.arrow.down")
                .font(EnterCalcFont.appFont(size: 9))
                .foregroundStyle(handleColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule(style: .continuous)
                        .fill(handleBackground)
                )
        }
            .offset(y: verticalCenterOffset)
        .frame(maxWidth: .infinity)
        .frame(height: max(height, 36))
        .contentShape(Rectangle())
        .highPriorityGesture(dragGesture)
        .accessibilityLabel(Text(localized("keypad.resize.label")))
        .accessibilityHint(Text(localized("keypad.resize.hint")))
        // Remembered so the Shift + Up/Down menu commands can step by points.
        .onChange(of: resizeReferenceHeight, initial: true) { _, newValue in
            lastKeypadResizeReferenceHeight = newValue
        }
    }

    func cancelKeypadResize(screen: CalculatorScreenSession) {
        let finalMultiplierText = String(format: "%.3f", normalizedKeypadHeightMultiplier(for: screen))
        DebugLog.emit("UI", "Keypad resize cancelled screen:\(screen.id) finalMultiplier:\(finalMultiplierText)")
        isResizingKeypadHeight = false
    }

    /// One press of Shift + Up/Down, in points so the step feels the same at any
    /// size. Matches macOS.
    static let keyboardDisplayResizeStep: CGFloat = 20

    /// Grows (positive) or shrinks (negative) the display, taking the space from
    /// the keypad. The split is otherwise drag-only, so without this a hardware
    /// keyboard or VoiceOver user cannot change it at all.
    func adjustDisplayHeightFromKeyboard(byPoints points: CGFloat) {
        // Landscape pins the keypad to full height, so there is nothing to move.
        guard lastKeypadResizeReferenceHeight > 1 else { return }

        let current = normalizedKeypadHeightMultiplier(for: activeScreen)
        // A bigger display means a smaller keypad, hence the inverted sign.
        let proposed = current - Double(points / lastKeypadResizeReferenceHeight)
        let clamped = clamp(proposed, to: 0.5...1.0)
        guard abs(clamped - current) > 0.0001 else { return }

        updateActiveScreenSettings { $0.keypadHeightMultiplier = clamped }
    }

    func normalizedKeypadHeightMultiplier(for screen: CalculatorScreenSession) -> Double {
        clamp(screen.settings.keypadHeightMultiplier, to: 0.5...1.0)
    }

    func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    func clamp(_ value: CGFloat, to range: ClosedRange<CGFloat>) -> CGFloat {
        min(max(value, range.lowerBound), range.upperBound)
    }

    func verticalLockedTranslation(_ value: DragGesture.Value) -> CGFloat {
        value.location.y - value.startLocation.y
    }

    func resetHistoryOverlayResizeState() {
        isResizingHistoryOverlay = false
        liveHistoryOverlayHeight = nil
        liveHistoryOverlayScreenID = nil
    }

    func dismissHistoryOverlay() {
        dismissActiveOverlay()
    }

    func dismissActiveOverlay() {
        if showsDuoSettings {
            closeSettings()
        }
        if activeOverlay == .rounding {
            activeScreen.viewModel.commitResultRoundingInteraction()
        }

        animateIfAllowed(.easeInOut(duration: 0.2)) {
            activeOverlay = nil
        }
        resetHistoryOverlayResizeState()
    }

    func toggleOverlay(_ overlay: IOSOverlayPane) {
        let wasActiveOverlay = activeOverlay

        if (overlay == .vat || overlay == .tip), wasActiveOverlay != overlay {
            seedSessionRates()
            pressEnterForPendingCalculation()
        }

        if wasActiveOverlay == .rounding,
           (overlay != .rounding || wasActiveOverlay == overlay) {
            activeScreen.viewModel.commitResultRoundingInteraction()
        }

        if overlay == .rounding {
            activeScreen.viewModel.beginResultRounding()
        }

        animateIfAllowed(.easeInOut(duration: 0.2)) {
            activeOverlay = activeOverlay == overlay ? nil : overlay
        }
        if activeOverlay != .history {
            resetHistoryOverlayResizeState()
        }
    }

    /// Closes the VAT or Tip pane, if one is open, before something else
    /// changes the display.
    func closeToolPane() {
        if activeOverlay == .vat || activeOverlay == .tip {
            dismissActiveOverlay()
        }
    }

    /// Captures the stored default rates into this scene's own state the first
    /// time a pane opens, so another scene changing the default can never
    /// change, and live-apply, this scene's rate.
    func seedSessionRates() {
        if sessionVATRate == nil { sessionVATRate = vatRate }
        if sessionTipRate == nil { sessionTipRate = tipRate }
    }

    /// Opening VAT or Tip over an unfinished sum (`10 + 5`) presses Enter for
    /// the person first, exactly as the Enter key would: the result, its
    /// history entry, and the Enter sound and haptic. The calculation still
    /// counts towards the review gate, but the pane opens in the same update,
    /// so `requestReviewIfEarned` never starts a wait for it.
    func pressEnterForPendingCalculation() {
        let screen = activeScreen
        guard screen.viewModel.hasPendingCalculation else { return }
        screen.viewModel.evaluate()
        triggerKeyPressFeedback(for: .equals)
    }

    func animateIfAllowed(_ animation: Animation, _ updates: @escaping () -> Void) {
        if reduceMotionEnabled {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction, updates)
            return
        }

        withAnimation(animation, updates)
    }


    func handleHistoryOverlayHardwareKey(_ event: IOSHardwareKeyEvent) -> Bool {
        guard activeOverlay == .history else { return false }

        switch event.keyCode {
        case .keyboardEscape, .keyboardEnd:
            dismissActiveOverlay()
            return true
        case .keyboardReturnOrEnter, .keypadEnter:
            // Return is =; with nothing to evaluate here it does nothing.
            return true
        case .keyboardDeleteOrBackspace, .keyboardDeleteForward:
            // Delete presses the trash: clears the history and closes, or
            // just closes when there is none (#145).
            if !activeScreen.viewModel.history.isEmpty {
                triggerHistoryClearFeedback(for: activeScreen)
                activeScreen.viewModel.clearHistory()
            }
            dismissActiveOverlay()
            return true
        default:
            // Suppress calculator input while history overlay is active.
            return true
        }
    }

    func handleRoundingOverlayHardwareKey(_ event: IOSHardwareKeyEvent) -> Bool {
        guard activeOverlay == .rounding else { return false }

        switch event.keyCode {
        case .keyboardUpArrow, .keyboardReturnOrEnter, .keypadEnter:
            // Return closes the pane, as in VAT and Tip.
            dismissActiveOverlay()
            return true
        case .keyboardEnd:
            dismissActiveOverlay()
            return true
        case .keyboardDownArrow:
            // Already in the rounding overlay; no additional down-arrow action.
            return true
        case .keyboardEscape:
            // Escape closes, like the close button (#145).
            dismissActiveOverlay()
            return true
        case .keyboardDeleteOrBackspace, .keyboardDeleteForward:
            // Delete presses the trash: rounding off, and the pane closes.
            activeScreen.viewModel.removeResultRounding()
            dismissActiveOverlay()
            return true
        default:
            return false
        }
    }

    /// A hardware keyboard's Down Arrow follows the same Settings switch as
    /// swiping down, so one switch turns off both ways in (#154).
    func openRoundingOverlayFromKeyboard() {
        guard activeOverlay != .rounding,
              !activeScreen.settings.disablesSwipeDownToRound else { return }
        toggleOverlay(.rounding)
    }

    func adjustRoundingSelectionFromKeyboard(delta: Int) -> Bool {
        guard activeOverlay == .rounding else { return false }

        let currentStep = activeScreen.viewModel.isResultRoundingEnabled
            ? activeScreen.viewModel.resultRoundingPrecision
            : 0
        let maximumStep = activeScreen.viewModel.maxResultRoundingPrecision
        let nextStep = min(max(currentStep + delta, 0), maximumStep)

        guard nextStep != currentStep else { return true }

        if nextStep == 0 {
            activeScreen.viewModel.removeResultRounding()
        } else {
            activeScreen.viewModel.setResultRoundingPrecision(nextStep)
        }
        // The arrows change the slider without VoiceOver's focus being on it,
        // so say the rounded result (#145).
        VoiceOver.announce(spokenDisplayValue(of: activeScreen.viewModel))

        return true
    }

    /// What the display shows, as VoiceOver should say it.
    func spokenDisplayValue(of viewModel: CalculatorViewModel) -> String {
        let state = viewModel.displaySpeechState
        return state.isError
            ? state.display
            : DisplaySpeech.spokenDisplay(state, localize: localized)
    }

    @ViewBuilder
    func overlayScrim(metrics: IOSLayoutMetrics) -> some View {
        let scrim = Color.black.opacity(metrics.mode == .padWide ? 0.22 : 0.4)
        // In upside-down portrait mode, exclude top edge to avoid dimming the nav area
        let edges: Edge.Set = (metrics.mode == .phonePortrait && counterRotatesForUpsideDownPortrait)
            ? [.leading, .trailing, .bottom]
            : .all

        scrim
            .ignoresSafeArea(edges: edges)
            .onTapGesture {
                dismissActiveOverlay()
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder
    func overlayPanel<Content: View>(metrics: IOSLayoutMetrics, @ViewBuilder content: () -> Content) -> some View {
        if metrics.usesBottomOverlaySheet {
            content()
                .frame(width: metrics.overlayPanelWidth, height: metrics.bottomOverlayPanelHeight)
                .padding(.bottom, metrics.overlayBottomPadding)
                .padding(.horizontal, metrics.mode == .phonePortrait ? metrics.outerPadding : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else {
            content()
                .frame(width: metrics.overlayPanelWidth)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: metrics.overlayAlignment)
                .padding(.top, metrics.topPadding)
                .padding(.bottom, metrics.overlayBottomPadding)
                .padding(.trailing, metrics.outerPadding + padPaneTrailingInset(metrics: metrics))
                // Up from the bottom into its place, never in from the side (#172).
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    func historyOverlayPanel<Content: View>(
        metrics: IOSLayoutMetrics,
        containerHeight: CGFloat,
        screen: CalculatorScreenSession,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let panelHeight = resolvedHistoryOverlayHeight(for: screen, metrics: metrics, containerHeight: containerHeight)

        if metrics.usesBottomOverlaySheet {
            if metrics.mode == .phonePortrait {
                content()
                    .frame(maxWidth: .infinity)
                    .frame(height: panelHeight)
                    // Book: over the focused calculator half only (#168).
                    .padding(.leading, foldPaneLeadingInset(metrics: metrics))
                    .padding(.trailing, foldPaneTrailingInset(metrics: metrics))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .ignoresSafeArea(edges: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                content()
                    .frame(width: metrics.overlayPanelWidth, height: panelHeight)
                    .padding(.bottom, metrics.overlayBottomPadding)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        } else {
            content()
                .frame(width: metrics.overlayPanelWidth, height: panelHeight)
                .padding(.bottom, metrics.overlayBottomPadding)
                .padding(.trailing, metrics.outerPadding + padPaneTrailingInset(metrics: metrics))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                // Up from the bottom into its place, never in from the side (#172).
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    func updateHistoryOverlayHeight(
        for screen: CalculatorScreenSession,
        metrics: IOSLayoutMetrics,
        containerHeight: CGFloat,
        dragValue: DragGesture.Value
    ) {
        let maximumHeight = maximumHistoryOverlayHeight(metrics: metrics, containerHeight: containerHeight)
        let minimumHeight = minimumHistoryOverlayHeight(maximumHeight: maximumHeight)

        if !isResizingHistoryOverlay {
            historyOverlayResizeGestureStartHeight = resolvedHistoryOverlayHeight(for: screen, metrics: metrics, containerHeight: containerHeight)
            isResizingHistoryOverlay = true
            liveHistoryOverlayScreenID = screen.id
        }

        let proposedHeight = historyOverlayResizeGestureStartHeight - verticalLockedTranslation(dragValue)
        let clampedHeight = clamp(proposedHeight, to: minimumHeight...maximumHeight)
        liveHistoryOverlayHeight = roundedHistoryOverlayHeight(clampedHeight)
    }

    func finishHistoryOverlayResize(for screen: CalculatorScreenSession, metrics: IOSLayoutMetrics, containerHeight: CGFloat) {
        let maximumHeight = maximumHistoryOverlayHeight(metrics: metrics, containerHeight: containerHeight)
        let minimumHeight = minimumHistoryOverlayHeight(maximumHeight: maximumHeight)
        let resolvedHeight = resolvedHistoryOverlayHeight(for: screen, metrics: metrics, containerHeight: containerHeight)

        if abs(resolvedHeight - minimumHeight) < 1 {
            screen.updateHistoryOverlayHeight(nil)
        } else {
            screen.updateHistoryOverlayHeight(Double(resolvedHeight))
        }

        isResizingHistoryOverlay = false
        liveHistoryOverlayHeight = nil
        liveHistoryOverlayScreenID = nil
    }

    func resolvedHistoryOverlayHeight(for screen: CalculatorScreenSession, metrics: IOSLayoutMetrics, containerHeight: CGFloat) -> CGFloat {
        let maximumHeight = maximumHistoryOverlayHeight(metrics: metrics, containerHeight: containerHeight)
        let minimumHeight = minimumHistoryOverlayHeight(maximumHeight: maximumHeight)

        if liveHistoryOverlayScreenID == screen.id, let liveHistoryOverlayHeight {
            return clamp(liveHistoryOverlayHeight, to: minimumHeight...maximumHeight)
        }

        guard let storedHeight = screen.historyOverlayHeight else {
            return defaultHistoryOverlayHeight(metrics: metrics, containerHeight: containerHeight)
        }

        return clamp(CGFloat(storedHeight), to: minimumHeight...maximumHeight)
    }

    func roundedHistoryOverlayHeight(_ height: CGFloat) -> CGFloat {
        height.rounded(.toNearestOrAwayFromZero)
    }

    func defaultHistoryOverlayHeight(metrics: IOSLayoutMetrics, containerHeight: CGFloat) -> CGFloat {
        let maximumHeight = maximumHistoryOverlayHeight(metrics: metrics, containerHeight: containerHeight)
        let minimumHeight = minimumHistoryOverlayHeight(maximumHeight: maximumHeight)
        return min(maximumHeight, minimumHeight * 1.5)
    }

    func minimumHistoryOverlayHeight(maximumHeight: CGFloat) -> CGFloat {
        min(maximumHeight, 160)
    }

    func maximumHistoryOverlayHeight(metrics: IOSLayoutMetrics, containerHeight: CGFloat) -> CGFloat {
        let verticalInsets = metrics.overlayBottomPadding + (metrics.usesBottomOverlaySheet ? 0 : metrics.topPadding)
        let maximum = max(0, min(containerHeight * 0.8, containerHeight - verticalInsets))
        // Tabletop: below the fold only (#132).
        return metrics.foldPosture == .tabletop ? min(maximum, metrics.foldBottomHalfHeight) : maximum
    }

    func currentDeviceFamily() -> IOSDeviceFamily {
#if canImport(UIKit)
        return UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phone
#else
        return .phone
#endif
    }

    func currentInterfaceOrientationIsLandscape(fallbackSize: CGSize) -> Bool {
#if canImport(UIKit)
        switch UIDevice.current.orientation {
        case .landscapeLeft, .landscapeRight:
            return true
        case .portrait, .portraitUpsideDown:
            return false
        default:
            return fallbackSize.width > fallbackSize.height
        }
#else
        return fallbackSize.width > fallbackSize.height
#endif
    }

    func currentScreenReferenceSize(fallbackSize: CGSize) -> CGSize {
#if canImport(UIKit)
        UIScreen.main.bounds.size
#else
        fallbackSize
#endif
    }

}

// Modal settings sheet bound to the persisted preferences. Edits are held as
// drafts and committed on dismiss to avoid churn while the user is choosing.
private struct IOSSettingsSheet: View {
    let titleKey: String
    let appearanceLabelKey: String
    @Binding var selectedTheme: String
    @Binding var selectedLanguage: String
    @Binding var usesScientificNotation: Bool
    @Binding var selectedNumberFormat: String
    @Binding var selectedCurrencySymbol: String
    @Binding var disablesSwipeDownToRound: Bool
    let availableLanguages: [LanguageOption]
    let counterRotatesForUpsideDownPortrait: Bool
    /// Set when shown in place rather than presented (#168): closes it.
    let onClose: (() -> Void)?
    @State private var draftTheme: AppTheme
    @State private var draftLanguage: String
    @State private var draftScientificNotation: Bool
    @State private var draftNumberFormat: NumberFormatStyle
    @State private var draftCurrencySymbol: String
    @State private var draftDisablesSwipeDownToRound: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dismiss) private var dismiss
    // Body's default point size, not 1.0: see displayDynamicTypePointSize.
    @ScaledMetric(relativeTo: .body) private var settingsDynamicTypePointSize: CGFloat = 17
    private var settingsDynamicTypeScale: CGFloat { settingsDynamicTypePointSize / 17 }
    // Global and live, unlike the per-page drafts below: the sheet resizes as the
    // slider moves, which is the preview.
    @AppStorage(TextSizePreference.storageKey) private var storedTextSize = TextSizePreference.system.rawValue

    init(
        titleKey: String,
        appearanceLabelKey: String,
        selectedTheme: Binding<String>,
        selectedLanguage: Binding<String>,
        usesScientificNotation: Binding<Bool>,
        selectedNumberFormat: Binding<String>,
        selectedCurrencySymbol: Binding<String>,
        disablesSwipeDownToRound: Binding<Bool>,
        availableLanguages: [LanguageOption],
        counterRotatesForUpsideDownPortrait: Bool,
        onClose: (() -> Void)? = nil
    ) {
        self.titleKey = titleKey
        self.appearanceLabelKey = appearanceLabelKey
        self._selectedTheme = selectedTheme
        self._selectedLanguage = selectedLanguage
        self._usesScientificNotation = usesScientificNotation
        self._selectedNumberFormat = selectedNumberFormat
        self._selectedCurrencySymbol = selectedCurrencySymbol
        self._disablesSwipeDownToRound = disablesSwipeDownToRound
        self.availableLanguages = availableLanguages
        self.counterRotatesForUpsideDownPortrait = counterRotatesForUpsideDownPortrait
        self.onClose = onClose
        _draftTheme = State(initialValue: AppTheme(rawValue: selectedTheme.wrappedValue) ?? .system)
        _draftLanguage = State(initialValue: selectedLanguage.wrappedValue)
        _draftScientificNotation = State(initialValue: usesScientificNotation.wrappedValue)
        _draftNumberFormat = State(initialValue: NumberFormatStyle(rawValue: selectedNumberFormat.wrappedValue) ?? NumberFormatStyle.detected())
        _draftCurrencySymbol = State(initialValue: selectedCurrencySymbol.wrappedValue)
        _draftDisablesSwipeDownToRound = State(initialValue: disablesSwipeDownToRound.wrappedValue)
    }

    private var palette: Palette {
        Palette.forScheme(colorScheme, increasedContrast: colorSchemeContrast == .increased)
    }

    private var themeSelection: Binding<AppTheme> {
        Binding(
            get: { draftTheme },
            set: { draftTheme = $0 }
        )
    }

    private var numberFormatSelection: Binding<NumberFormatStyle> {
        Binding(
            get: { draftNumberFormat },
            set: { draftNumberFormat = $0 }
        )
    }

    private func commitDraftSettings() {
        selectedTheme = draftTheme.rawValue
        selectedLanguage = draftLanguage
        usesScientificNotation = draftScientificNotation
        selectedNumberFormat = draftNumberFormat.rawValue
        selectedCurrencySymbol = draftCurrencySymbol
        disablesSwipeDownToRound = draftDisablesSwipeDownToRound
    }

    private func creditAttributedString() -> AttributedString {
        let part1 = AttributedString(localized("settings.credit.part1"))
        var linkText = AttributedString(localized("settings.credit.linkText"))
        linkText.link = URL(string: "https://github.com/tipliai/enterCalc")!
        let middle = AttributedString(localized("settings.credit.middle"))

        return part1 + linkText + middle
    }

    private var versionString: String {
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

    private var settingsAboutTextSize: CGFloat {
        min(max(12, 15 * settingsDynamicTypeScale), 30)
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

    @ViewBuilder
    private var textSizeRows: some View {
        Toggle(localized("settings.textSize.useSystem"), isOn: usesSystemTextSize)

        if !textSizePreference.followsSystem {
            LabeledContent(localized("settings.textSize"), value: localized(textSizePreference.localizationKey))
                .accessibilityHidden(true)

            HStack(spacing: 12) {
                Image(systemName: "textformat.size.smaller")
                    .accessibilityHidden(true)
                Slider(
                    value: textSizeIndex,
                    in: 0...Double(TextSizePreference.sizes.count - 1),
                    step: 1
                )
                .tint(palette.sliderTint)
                .accessibilityLabel(Text(localized("settings.textSize")))
                .accessibilityValue(Text(localized(textSizePreference.localizationKey)))
                Image(systemName: "textformat.size.larger")
                    .accessibilityHidden(true)
            }
        }
    }

    var body: some View {
        ZStack {
            palette.surface
                .ignoresSafeArea()

            NavigationStack {
                Form {
                    Section(localized("settings.appearance")) {
                        IOSSettingsPicker(title: localized(appearanceLabelKey), valueTitle: draftTheme.label, selection: themeSelection) {
                            ForEach(AppTheme.allCases, id: \.self) { theme in
                                Text(theme.label).tag(theme)
                            }
                        }
                    }

                    Section(localized("settings.language")) {
                        IOSSettingsPicker(
                            title: localized("settings.language.label"),
                            valueTitle: availableLanguages.first { $0.code == draftLanguage }?.displayName ?? draftLanguage,
                            selection: $draftLanguage
                        ) {
                            ForEach(availableLanguages, id: \.code) { language in
                                Text(language.displayName).tag(language.code)
                            }
                        }
                        IOSSettingsPicker(title: localized("settings.currency.symbol"), valueTitle: draftCurrencySymbol, keepsValueOnOneLine: true, selection: $draftCurrencySymbol) {
                            ForEach(CurrencyCatalog.all) { option in
                                Text(option.symbol).tag(option.symbol)
                            }
                        }
                    }

                    Section(localized("settings.userInterface")) {
                        IOSSettingsPicker(title: localized("settings.numberFormat.style"), valueTitle: draftNumberFormat.example, keepsValueOnOneLine: true, selection: numberFormatSelection) {
                            ForEach(NumberFormatStyle.allCases, id: \.self) { style in
                                Text(style.example).tag(style)
                            }
                        }

                        textSizeRows

                        Toggle(localized("settings.numberFormat.scientific"), isOn: $draftScientificNotation)
                        Toggle(localized("settings.rounding.disableSwipeDown"), isOn: $draftDisablesSwipeDownToRound)
                    }

                    Section(localized("settings.credits")) {
                        // Plain system font, not the app font: the only bundled
                        // non-thin weight is SemiBold, which reads as bold for
                        // standing text and does not match the setting rows
                        // above. This is supporting copy, not emphasis.
                        Text(creditAttributedString())
                            .font(.system(size: settingsAboutTextSize))
                            .tint(palette.foregroundAccent)
                        // Version and the feedback link share a row: both are
                        // "about this app", and it keeps the section to two rows.
                        HStack(spacing: 12) {
                            Text(String(format: localized("settings.credits.version"), versionString))
                                .font(.system(size: settingsAboutTextSize))
                                .foregroundStyle(.secondary)

                            Spacer(minLength: 0)

                            Link(localized("settings.feedback"), destination: SupportLinks.supportURL)
                                .font(.system(size: settingsAboutTextSize))
                                .tint(palette.foregroundAccent)
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .background(palette.surface)
                .navigationTitle(localized(titleKey))
                .iosInlineNavigationBarTitle()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            commitDraftSettings()
                            if let onClose {
                                onClose()
                            } else {
                                dismiss()
                            }
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel(Text(localized("settings.close")))
                        // Escape on a hardware keyboard closes Settings (#145).
                        .keyboardShortcut(.cancelAction)
                    }
                }
            }
        }
        .iosSheetBackground(palette.surface)
        .onDisappear {
            commitDraftSettings()
        }
        .rotationEffect(.degrees(counterRotatesForUpsideDownPortrait ? 180 : 0))
    }
}

/// A Settings picker whose chosen value stays readable at accessibility text
/// sizes. A menu-style Picker draws its value in a one-line pop-up button, so
/// on a narrow screen at those sizes it truncates in the middle
/// ("Defa…lish)"). There the row becomes the label over a Menu whose label
/// wraps; the menu holds the same Picker, so the choices and the checkmark are
/// unchanged. Below accessibility sizes it is the plain Picker, as before.
private struct IOSSettingsPicker<SelectionValue: Hashable, Content: View>: View {
    let title: String
    let valueTitle: String
    /// A value that is one number (the Number style sample, a currency symbol)
    /// stays on one line and shrinks to fit rather than breaking inside it.
    var keepsValueOnOneLine = false
    @Binding var selection: SelectionValue
    @ViewBuilder let content: () -> Content
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .accessibilityHidden(true)
                Menu {
                    Picker(title, selection: $selection, content: content)
                        .pickerStyle(.inline)
                        .labelsHidden()
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: valueTitle)
                            .multilineTextAlignment(.leading)
                            .lineLimit(keepsValueOnOneLine ? 1 : nil)
                            .minimumScaleFactor(keepsValueOnOneLine ? 0.4 : 1)
                            .fixedSize(horizontal: false, vertical: !keepsValueOnOneLine)
                        Image(systemName: "chevron.up.chevron.down")
                            .imageScale(.small)
                            .accessibilityHidden(true)
                    }
                    // A concrete gray, not hierarchical .secondary, which a
                    // Form Menu would resolve against its tint.
                    .foregroundStyle(Color.secondary)
                    // The system pop-up button insets its value by about this much.
                    .padding(.leading, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(title))
                .accessibilityValue(Text(verbatim: valueTitle))
            }
        } else {
            Picker(title, selection: $selection, content: content)
        }
    }
}

// Slide-up panel for choosing rounding precision. The slider maps onto an
// exponential curve so low digit counts (the common cases) get more travel,
// with discrete snap points and a leading "off" position.
private struct IOSRoundingPanel: View {
    let palette: Palette
    let metrics: IOSLayoutMetrics
    let isEnabled: Bool
    let precision: Int
    let maxPrecision: Int
    /// The rounded result as VoiceOver should say it.
    let spokenValue: String
    let bottomSafeAreaInset: CGFloat
    /// Whether the device is rotated upside-down; used to conditionally hide borders and adjust safe-area handling
    let isUpsideDownPortrait: Bool
    let onSelectionChanged: (Int?) -> Void
    let onTickSelectionChanged: () -> Void
    let onDisableAndDismiss: () -> Void
    let onDismiss: () -> Void
    @State private var sliderValue: Double
    @Environment(\.paneTextScale) private var textScale

    /// The header buttons grow with the pane text (#152), never below 44pt.
    private var headerHitTarget: CGFloat {
        PaneTextScale.grown(max(metrics.headerButtonSize, 44), by: textScale)
    }

    private var headerIconSize: CGFloat {
        PaneTextScale.grown(metrics.headerButtonSize, by: textScale)
    }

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
        metrics: IOSLayoutMetrics,
        isEnabled: Bool,
        precision: Int,
        maxPrecision: Int,
        spokenValue: String,
        bottomSafeAreaInset: CGFloat = 0,
        isUpsideDownPortrait: Bool = false,
        onSelectionChanged: @escaping (Int?) -> Void,
        onTickSelectionChanged: @escaping () -> Void = {},
        onDisableAndDismiss: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.palette = palette
        self.metrics = metrics
        self.isEnabled = isEnabled
        self.precision = precision
        self.maxPrecision = max(0, maxPrecision)
        self.spokenValue = spokenValue
        self.bottomSafeAreaInset = bottomSafeAreaInset
        self.isUpsideDownPortrait = isUpsideDownPortrait
        self.onSelectionChanged = onSelectionChanged
        self.onTickSelectionChanged = onTickSelectionChanged
        self.onDisableAndDismiss = onDisableAndDismiss
        self.onDismiss = onDismiss
        let initialPosition = IOSRoundingPanel.sliderPosition(
            for: IOSRoundingPanel.stepIndex(isEnabled: isEnabled, precision: precision, maxPrecision: max(0, maxPrecision))
        )
        _sliderValue = State(initialValue: initialPosition)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.panelSpacing) {
            roundingOverlayHeader

            VStack(spacing: 8) {
                Slider(
                    value: Binding(
                        get: { sliderValue },
                        set: { newValue in
                            let previousStepIndex = stepIndex(for: sliderValue)
                            let clamped = min(max(newValue, 0), 1)
                            let snappedStepIndex = stepIndex(for: clamped)
                            let snappedPosition = sliderPosition(for: snappedStepIndex)
                            guard snappedStepIndex != previousStepIndex else { return }
                            sliderValue = snappedPosition
                            onTickSelectionChanged()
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
                .accessibilityLabel(Text(localized("rounding.title")))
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
                                    .paneAppFont(size: metrics.panelSecondaryFontSize)
                                    .foregroundStyle(palette.textSecondary)
                                    .offset(x: offIconOffset(width: geometry.size.width), y: -3)
                            } else {
                                Capsule(style: .continuous)
                                    .fill(palette.textSecondary.opacity(0.35))
                                    .frame(width: 2, height: 5)
                                    .offset(x: tickOffset(for: stepIndex, width: geometry.size.width))
                            }
                        }
                    }
                }
                .frame(height: PaneTextScale.grown(26, by: textScale))
            }
        }
        .padding(.horizontal, metrics.panelHorizontalPadding)
        .padding(.top, 0)
        .padding(.bottom, metrics.panelVerticalPadding + bottomSafeAreaInset)
        .frame(maxWidth: .infinity, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            Rectangle()
                .fill(palette.historyBackground)
        )
        .overlay(
            panelBorder()
        )
        .onChange(of: precision) { _, newValue in
            sliderValue = sliderPosition(for: Self.stepIndex(isEnabled: isEnabled, precision: newValue, maxPrecision: maxPrecision))
        }
        .onChange(of: isEnabled) { _, newValue in
            sliderValue = sliderPosition(for: Self.stepIndex(isEnabled: newValue, precision: precision, maxPrecision: maxPrecision))
        }
        .contentShape(Rectangle())
    }

    private var roundingOverlayHeader: some View {
        let hitTargetSize = headerHitTarget

        return ZStack {
            Text(localized("rounding.title"))
                .paneAppFont(size: metrics.panelSecondaryFontSize + 1)
                .foregroundStyle(palette.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, hitTargetSize)

            HStack(spacing: 0) {
                disableAndDismissButton
                Spacer(minLength: 0)
                dismissButton
            }
        }
        .frame(minHeight: hitTargetSize)
    }

    private var dismissButton: some View {
        let hitTargetSize = headerHitTarget

        return Button(action: onDismiss) {
            Image(systemName: "xmark")
                .paneAppFont(size: metrics.panelPrimaryFontSize * 1.15)
                .frame(width: headerIconSize, height: headerIconSize)
                .foregroundColor(palette.textSecondary)
        }
        .frame(width: hitTargetSize, height: hitTargetSize, alignment: .center)
        .contentShape(Rectangle())
        .buttonStyle(.plain)
        .accessibilityLabel(Text(localized("close")))
    }

    private var disableAndDismissButton: some View {
        let hitTargetSize = headerHitTarget

        return Button(action: onDisableAndDismiss) {
            Image(systemName: "trash")
                .paneAppFont(size: metrics.panelPrimaryFontSize * 1.15)
                .frame(width: headerIconSize, height: headerIconSize)
                .foregroundColor(palette.textSecondary)
        }
        .frame(width: hitTargetSize, height: hitTargetSize, alignment: .center)
        .contentShape(Rectangle())
        .buttonStyle(.plain)
        .accessibilityLabel(Text(localized("rounding.remove")))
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
        markerOffset(for: Self.offStepIndex, width: width, markerWidth: 14) + 13
    }

    private func markerOffset(for stepIndex: Int, width: CGFloat, markerWidth: CGFloat) -> CGFloat {
        let trackLeadingInset: CGFloat = 10
        let trackTrailingInset: CGFloat = 10
        let usableWidth = max(width - trackLeadingInset - trackTrailingInset, 0)
        let centerX = trackLeadingInset + CGFloat(sliderPosition(for: stepIndex)) * usableWidth
        return centerX - markerWidth * 0.5
    }

    // Maps a step index to a 0...1 track position on the exponential curve so the
    // tick marks and thumb stay aligned with the snap points.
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

    /// Provides the border for the rounding panel with conditional hiding in landscape and upside-down modes.
    /// - Returns: A clear border in landscape/upside-down modes, otherwise a visible border
    @ViewBuilder
    private func panelBorder() -> some View {
        let shouldHideBorder = metrics.mode == .phoneLandscape || (metrics.mode == .phonePortrait && isUpsideDownPortrait)
        if shouldHideBorder {
            Rectangle().stroke(Color.clear, lineWidth: 0)
        } else {
            Rectangle().stroke(palette.buttonBorder, lineWidth: 1)
        }
    }
}

// Slide-up panel listing past calculations. Supports drag-to-resize, an empty
// state that adapts to orientation, and per-row context menu copy actions.
private struct IOSHistoryPanel: View {
    let entries: [HistoryEntry]
    let palette: Palette
    let metrics: IOSLayoutMetrics
    let clearFeedbackVersion: Int
    let usesSurfaceBackground: Bool
    let bottomSafeAreaInset: CGFloat
    let isResizing: Bool
    let onResizeChanged: ((DragGesture.Value) -> Void)?
    let onResizeEnded: (() -> Void)?
    let onSelect: (HistoryEntry) -> Void
    let onClear: () -> Void
    let onDismiss: () -> Void
    let onCopyEntry: (HistoryEntry) -> Void
    let onCopyOperationEntry: (HistoryEntry) -> Void
    /// The operation line as drawn: repeating results marked (`33.3̅…`).
    let presentLine: (HistoryEntry, String) -> String
    @Environment(\.colorScheme) private var colorScheme
    // Body's default point size, not 1.0: see displayDynamicTypePointSize.
    @ScaledMetric(relativeTo: .body) private var historyDynamicTypePointSize: CGFloat = 17
    private var historyDynamicTypeScale: CGFloat { historyDynamicTypePointSize / 17 }
    @State private var didClearHistoryInOverlay: Bool = false
    @State private var hadEntriesWhilePresented: Bool = false
    /// The list's width, which doesn't depend on the text, for fitting each
    /// entry's longest number on one line.
    @State private var historyListWidth: CGFloat = 0

    private var showsCloseButton: Bool {
        // Book: history is part of the page, not a pane to close (#132).
        metrics.mode == .phonePortrait && metrics.foldPosture != .book
    }

    init(
        entries: [HistoryEntry],
        palette: Palette,
        metrics: IOSLayoutMetrics,
        clearFeedbackVersion: Int = 0,
        usesSurfaceBackground: Bool = false,
        bottomSafeAreaInset: CGFloat = 0,
        isResizing: Bool = false,
        onResizeChanged: ((DragGesture.Value) -> Void)? = nil,
        onResizeEnded: (() -> Void)? = nil,
        onSelect: @escaping (HistoryEntry) -> Void,
        onClear: @escaping () -> Void,
        onDismiss: @escaping () -> Void,
        onCopyEntry: @escaping (HistoryEntry) -> Void,
        onCopyOperationEntry: @escaping (HistoryEntry) -> Void,
        presentLine: @escaping (HistoryEntry, String) -> String = { $1 }
    ) {
        self.entries = entries
        self.palette = palette
        self.metrics = metrics
        self.clearFeedbackVersion = clearFeedbackVersion
        self.usesSurfaceBackground = usesSurfaceBackground
        self.bottomSafeAreaInset = bottomSafeAreaInset
        self.isResizing = isResizing
        self.onResizeChanged = onResizeChanged
        self.onResizeEnded = onResizeEnded
        self.onSelect = onSelect
        self.onClear = onClear
        self.onDismiss = onDismiss
        self.onCopyEntry = onCopyEntry
        self.onCopyOperationEntry = onCopyOperationEntry
        self.presentLine = presentLine
    }

    /// The phone's landscape column reads from its top; the iPad's column
    /// and pane centre the message, like the Duo's (#172).
    private var alignsEmptyStateToTop: Bool {
        metrics.mode == .phoneLandscape
    }

    private var shouldShowAfterClearMessage: Bool {
        metrics.mode != .phonePortrait
    }

    private var emptyHistoryMessage: String {
        if didClearHistoryInOverlay || hadEntriesWhilePresented {
            return ""
        }
        return localized("history.empty")
    }

    private var panelBackgroundColor: Color {
        usesSurfaceBackground ? palette.surface : palette.historyBackground
    }

    private var boundedHistoryTextScale: CGFloat {
        min(max(historyDynamicTypeScale, 0.8), 2.25)
    }

    private func scaledHistoryFontSize(_ base: CGFloat, maxMultiplier: CGFloat = 2.1) -> CGFloat {
        // boundedHistoryTextScale already sets the floor, below 1 for the smaller
        // Text Size settings (#148).
        min(base * boundedHistoryTextScale, base * maxMultiplier)
    }

    /// An entry's operation size: the usual history size, made smaller only
    /// when its longest number would not fit on one line of the tile (large
    /// text in the narrow landscape column), so it wraps between terms.
    private func historyExpressionFontSize(_ lineText: String) -> CGFloat {
        let base = scaledHistoryFontSize(metrics.panelSecondaryFontSize)
        let textWidth = historyTextWidth
        guard textWidth > 0 else { return base }
        let font = EnterCalcFont.platformFont(size: base)
        return DisplayTextSizing.operationFontSize(base, fitting: lineText, width: DisplayTextSizing.operationFitWidth(textWidth)) { run in
            ceil((run as NSString).size(withAttributes: [.font: font]).width)
        }
    }

    /// The width a tile's text has: the list less its own inset and the
    /// tile's padding, on both sides. Zero until the list is measured.
    private var historyTextWidth: CGFloat {
        historyListWidth - 2 * (metrics.panelTilePadding + 6) - 2 * metrics.panelTilePadding
    }

    private static let historyResultMinimumScale: CGFloat = 0.3

    /// Whether an entry's result fits one line once shrunk as far as allowed.
    /// A longer one (an expanded result with scientific notation off) wraps
    /// instead, so no digit is ever cut off.
    private func historyResultFitsOnOneLine(_ result: String) -> Bool {
        let textWidth = historyTextWidth
        guard textWidth > 0 else { return true }
        let font = EnterCalcFont.platformFont(size: scaledHistoryFontSize(metrics.panelPrimaryFontSize))
        let resultWidth = ceil((result as NSString).size(withAttributes: [.font: font]).width)
        return DisplayTextSizing.fitsOnOneLine(
            textWidth: resultWidth,
            in: textWidth,
            minimumScale: Self.historyResultMinimumScale
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.panelSpacing) {
            if let onResizeChanged {
                historyOverlayHeader(onResizeChanged: onResizeChanged)
            }

            if entries.isEmpty {
                if emptyHistoryMessage.isEmpty {
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text(emptyHistoryMessage)
                        .font(EnterCalcFont.appFont(size: scaledHistoryFontSize(metrics.panelSecondaryFontSize + 2, maxMultiplier: 2.0)))
                        .foregroundColor(palette.textSecondary)
                        .multilineTextAlignment(alignsEmptyStateToTop ? .leading : .center)
                        .padding(.top, alignsEmptyStateToTop ? metrics.panelVerticalPadding : 0)
                        .padding(.leading, alignsEmptyStateToTop ? metrics.panelHorizontalPadding : 0)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignsEmptyStateToTop ? .topLeading : .center)
                }
            } else {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: metrics.panelItemSpacing) {
                        ForEach(entries) { entry in
                            IOSContextMenuContainer(
                                sections: [
                                    IOSContextMenuSection(actions: [
                                        IOSContextMenuAction(
                                            title: localized("copy"),
                                            systemImage: "doc.on.doc",
                                            handler: { onCopyEntry(entry) }
                                        ),
                                        IOSContextMenuAction(
                                            title: localized("history.copyOperation"),
                                            systemImage: "doc.on.doc",
                                            handler: { onCopyOperationEntry(entry) }
                                        )
                                    ])
                                ]
                            ) {
                                Button {
                                    onSelect(entry)
                                } label: {
                                    VStack(alignment: .trailing, spacing: 4) {
                                        let expression = entry.displayExpression.contains("≈")
                                            ? entry.displayExpression
                                            : entry.displayExpression + " ="
                                        // Wraps only between terms, as the display does:
                                        // never inside a number or before a lone "=".
                                        let lineText = DisplayTextSizing.operationLineText(presentLine(entry, expression))
                                        let historyStyled = DisplayRichText.looksLikeMeasurement(entry.displayResult)
                                        DisplayRichText.text(
                                            lineText,
                                            styled: historyStyled,
                                            fontSize: historyExpressionFontSize(lineText),
                                            unitScale: DisplayRichText.operationUnitScale
                                        )
                                            .font(EnterCalcFont.appFont(size: historyExpressionFontSize(lineText)))
                                            .repeatingDecimalBars()
                                            .foregroundColor(palette.textSecondary)
                                            .multilineTextAlignment(.trailing)
                                            .frame(maxWidth: .infinity, alignment: .trailing)
                                            .accessibilityLabel(Text(verbatim: expression))
                                        let resultFitsOnOneLine = historyResultFitsOnOneLine(entry.displayResult)
                                        DisplayRichText.text(
                                            entry.displayResult,
                                            styled: historyStyled,
                                            fontSize: scaledHistoryFontSize(metrics.panelPrimaryFontSize),
                                            unitScale: DisplayRichText.unitScale
                                        )
                                            .font(EnterCalcFont.appFont(size: scaledHistoryFontSize(metrics.panelPrimaryFontSize)))
                                            .foregroundColor(palette.textPrimary)
                                            // One number: shrink it to fit rather than break
                                            // it, unless even the smallest size is too wide;
                                            // then it wraps, so no digit is cut off.
                                            .lineLimit(resultFitsOnOneLine ? 1 : nil)
                                            .minimumScaleFactor(resultFitsOnOneLine ? Self.historyResultMinimumScale : 1)
                                            .frame(maxWidth: .infinity, alignment: .trailing)
                                    }
                                    .padding(metrics.panelTilePadding)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                                    .background(
                                        RoundedRectangle(cornerRadius: metrics.panelTileCornerRadius, style: .continuous)
                                            .fill(palette.historyTileBackground)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.top, 2)
                    .padding(.leading, metrics.panelTilePadding + 6)
                    .padding(.trailing, metrics.panelTilePadding + 6)
                    .padding(.bottom, metrics.panelVerticalPadding)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(
                    GeometryReader { geometry in
                        Color.clear
                            .onAppear { historyListWidth = geometry.size.width }
                            .onChange(of: geometry.size.width) { _, width in historyListWidth = width }
                    }
                )
            }
        }
        .padding(.horizontal, metrics.panelHorizontalPadding)
        .padding(.top, 0)
        .padding(.bottom, metrics.panelVerticalPadding + bottomSafeAreaInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            Rectangle()
                .fill(panelBackgroundColor)
        )
        .overlay(
            // Beside the calculator (landscape, and the Duo's book layout),
            // history stands alone with no box around it (#132).
            Rectangle()
                .stroke(palette.buttonBorder, lineWidth: 1)
                .opacity(metrics.usesInlineLandscapeHistory ? 0 : 1)
        )
        .onChange(of: entries.count) { _, count in
            if count > 0 {
                hadEntriesWhilePresented = true
                didClearHistoryInOverlay = false
            }
        }
        .onChange(of: clearFeedbackVersion) { _, _ in
            guard shouldShowAfterClearMessage else {
                didClearHistoryInOverlay = false
                return
            }

            didClearHistoryInOverlay = true
        }
        .onAppear {
            hadEntriesWhilePresented = !entries.isEmpty
        }
        .contentShape(Rectangle())
    }

    private func historyOverlayHeader(onResizeChanged: @escaping (DragGesture.Value) -> Void) -> some View {
        let headerControlSize = max(metrics.headerButtonSize, 44)

        return ZStack {
            historyResizeHandle(onResizeChanged: onResizeChanged, rowHeight: headerControlSize)

            HStack(spacing: 0) {
                if !entries.isEmpty {
                    floatingHistoryActionButton
                } else {
                    Color.clear
                        .frame(width: headerControlSize, height: headerControlSize)
                }

                Spacer(minLength: 0)

                if showsCloseButton {
                    floatingHistoryDismissButton
                } else {
                    Color.clear
                        .frame(width: headerControlSize, height: headerControlSize)
                }
            }
        }
        .frame(height: headerControlSize)
    }

    private var floatingHistoryDismissButton: some View {
        let hitTargetSize = max(metrics.headerButtonSize, 44)

        return Button(action: onDismiss) {
            Image(systemName: "xmark")
                .font(EnterCalcFont.appFont(size: metrics.panelPrimaryFontSize * 1.15))
                .frame(width: metrics.headerButtonSize, height: metrics.headerButtonSize)
                .foregroundColor(palette.textSecondary)
        }
        .frame(width: hitTargetSize, height: hitTargetSize, alignment: .center)
        .contentShape(Rectangle())
        .buttonStyle(.plain)
        .accessibilityLabel(Text(localized("close")))
    }

    private var floatingHistoryActionButton: some View {
        let hitTargetSize = max(metrics.headerButtonSize, 44)

        return Button {
            if entries.isEmpty {
                onDismiss()
            } else {
                onClear()
            }
        } label: {
            Image(systemName: "trash")
                .font(EnterCalcFont.appFont(size: metrics.panelPrimaryFontSize * 1.15))
                .frame(width: metrics.headerButtonSize, height: metrics.headerButtonSize)
                .foregroundColor(palette.textSecondary)
        }
        .frame(width: hitTargetSize, height: hitTargetSize, alignment: .center)
        .contentShape(Rectangle())
        .buttonStyle(.plain)
        .accessibilityLabel(Text(localized("history.clear")))
    }

    private func historyResizeHandle(onResizeChanged: @escaping (DragGesture.Value) -> Void, rowHeight: CGFloat) -> some View {
        let accentColor = palette.foregroundAccent
        let handleColor = isResizing ? accentColor : palette.textSecondary.opacity(colorScheme == .dark ? 0.65 : 0.4)
        let lineColor = handleColor
        let dragGesture = DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                onResizeChanged(value)
            }
            .onEnded { _ in
                onResizeEnded?()
            }

        let handleBackground = palette.historyBackground
        let handleWidth = min(120, max(84, metrics.overlayPanelWidth * 0.42))

        let handle = ZStack {
            RoundedRectangle(cornerRadius: 0.5, style: .continuous)
                .fill(lineColor)
                .frame(width: handleWidth)
                .frame(height: isResizing ? 2 : 1)

            Image(systemName: "arrow.up.arrow.down")
                .font(EnterCalcFont.appFont(size: 9))
                .foregroundStyle(handleColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule(style: .continuous)
                        .fill(handleBackground)
                )
        }
        .frame(width: handleWidth, height: rowHeight)
        .contentShape(Rectangle())
        .highPriorityGesture(dragGesture)
        .accessibilityLabel(Text(localized("a11y.resize.history")))
        .accessibilityHint(Text(localized("a11y.resize.history.hint")))

        return handle
    }
}

// One entry in a long-press context menu.
private struct IOSContextMenuAction {
    let title: String
    let systemImage: String?
    var isDisabled: Bool = false
    let handler: () -> Void
}

// A group of related actions, rendered as a divided section in the menu.
private struct IOSContextMenuSection {
    let actions: [IOSContextMenuAction]
}

private enum IOSContextMenuPreviewStyle {
    case transformedSource
    case hidden
}

// SwiftUI wrapper that attaches a UIKit context menu to arbitrary content,
// since UIKit's interaction gives finer control over the preview than SwiftUI's.
private struct IOSContextMenuContainer<Content: View>: View {
    let sections: [IOSContextMenuSection]
    let previewStyle: IOSContextMenuPreviewStyle
    let content: Content

    init(
        sections: [IOSContextMenuSection],
        previewStyle: IOSContextMenuPreviewStyle = .transformedSource,
        @ViewBuilder content: () -> Content
    ) {
        self.sections = sections
        self.previewStyle = previewStyle
        self.content = content()
    }

    var body: some View {
#if canImport(UIKit)
        IOSContextMenuRepresentable(sections: sections, previewStyle: previewStyle, content: content)
#else
        content
#endif
    }
}

#if canImport(UIKit)
// Bridges the SwiftUI content into a UIKit host so a UIContextMenuInteraction
// can be installed with the requested sections and preview style.
private struct IOSContextMenuRepresentable<Content: View>: UIViewControllerRepresentable {
    let sections: [IOSContextMenuSection]
    let previewStyle: IOSContextMenuPreviewStyle
    let content: Content

    func makeUIViewController(context: Context) -> IOSContextMenuHostingViewController {
        IOSContextMenuHostingViewController(rootView: AnyView(content), sections: sections, previewStyle: previewStyle)
    }

    func updateUIViewController(_ uiViewController: IOSContextMenuHostingViewController, context: Context) {
        uiViewController.update(rootView: AnyView(content), sections: sections, previewStyle: previewStyle)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiViewController: IOSContextMenuHostingViewController,
        context: Context
    ) -> CGSize? {
        let targetSize = CGSize(
            width: proposal.width ?? UIScreen.main.bounds.width,
            height: proposal.height ?? UIView.layoutFittingExpandedSize.height
        )
        return uiViewController.sizeThatFits(in: targetSize)
    }
}

private final class IOSContextMenuHostingViewController: UIViewController, UIContextMenuInteractionDelegate {
    private let hostingController: UIHostingController<AnyView>
    private var sections: [IOSContextMenuSection]
    private var previewStyle: IOSContextMenuPreviewStyle

    init(rootView: AnyView, sections: [IOSContextMenuSection], previewStyle: IOSContextMenuPreviewStyle) {
        self.hostingController = UIHostingController(rootView: rootView)
        self.sections = sections
        self.previewStyle = previewStyle
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .clear
        // The host sits inside a laid-out SwiftUI view, so the window's safe
        // area must not inset its content again: a page made outside the
        // Duo's half-width pager, in or past the trailing safe area, had its
        // display narrowed and its gear shifted by that inset (#168).
        hostingController.safeAreaRegions = []
        addChild(hostingController)
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        hostingController.view.backgroundColor = .clear
        view.addSubview(hostingController.view)

        NSLayoutConstraint.activate([
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        hostingController.didMove(toParent: self)
        view.addInteraction(UIContextMenuInteraction(delegate: self))
    }

    func update(rootView: AnyView, sections: [IOSContextMenuSection], previewStyle: IOSContextMenuPreviewStyle) {
        hostingController.rootView = rootView
        self.sections = sections
        self.previewStyle = previewStyle
    }

    func sizeThatFits(in targetSize: CGSize) -> CGSize {
        hostingController.sizeThatFits(in: targetSize)
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard sections.contains(where: { !$0.actions.isEmpty }) else { return nil }

        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            self?.makeMenu()
        }
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        makeTargetedPreviewIfNeeded()
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        makeTargetedPreviewIfNeeded()
    }

    private func makeMenu() -> UIMenu {
        let childMenus = sections.compactMap { section -> UIMenu? in
            let actions = section.actions.map { action in
                UIAction(
                    title: action.title,
                    image: action.systemImage.flatMap(UIImage.init(systemName:)),
                    attributes: action.isDisabled ? [.disabled] : []
                ) { _ in
                    action.handler()
                }
            }

            guard !actions.isEmpty else { return nil }
            return UIMenu(title: "", options: .displayInline, children: actions)
        }

        return UIMenu(title: "", children: childMenus)
    }

    private func makeTargetedPreviewIfNeeded() -> UITargetedPreview? {
        guard let containerView = view.window ?? view.superview else { return nil }

        if previewStyle == .hidden {
            let previewView = UIView(frame: CGRect(origin: .zero, size: CGSize(width: 1, height: 1)))
            previewView.backgroundColor = .clear

            let parameters = UIPreviewParameters()
            parameters.backgroundColor = .clear
            parameters.visiblePath = UIBezierPath(rect: .zero)

            let center = containerView.convert(
                CGPoint(x: view.bounds.midX, y: view.bounds.midY),
                from: view
            )
            let target = UIPreviewTarget(container: containerView, center: center)
            return UITargetedPreview(view: previewView, parameters: parameters, target: target)
        }

        let previewTransform = accumulatedAffineTransform(from: view, to: containerView)
        guard !previewTransform.isIdentity else { return nil }
        guard let snapshot = hostingController.view.snapshotView(afterScreenUpdates: false) else { return nil }

        snapshot.frame = view.bounds
        snapshot.transform = previewTransform

        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear

        let center = containerView.convert(
            CGPoint(x: view.bounds.midX, y: view.bounds.midY),
            from: view
        )
        let target = UIPreviewTarget(container: containerView, center: center)
        return UITargetedPreview(view: snapshot, parameters: parameters, target: target)
    }

    private func accumulatedAffineTransform(from sourceView: UIView, to containerView: UIView) -> CGAffineTransform {
        var transform = CGAffineTransform.identity
        var currentView: UIView? = sourceView

        while let view = currentView, view !== containerView {
            transform = view.transform.concatenating(transform)
            currentView = view.superview
        }

        return transform
    }
}
#endif

// A selectable UI language: its locale code and the name shown in the picker.
private struct LanguageOption {
    let code: String
    let displayName: String
}

private extension View {
    @ViewBuilder
    func iosInlineNavigationBarTitle() -> some View {
#if canImport(UIKit)
        self.navigationBarTitleDisplayMode(.inline)
#else
        self
#endif
    }

    @ViewBuilder
    func iosSheetBackground(_ color: Color) -> some View {
#if canImport(UIKit)
        self.presentationBackground(color)
#else
        self
#endif
    }
}

// User-selectable theme. `blue` is a dark-based custom palette, so it reports a
// dark color scheme to the system while supplying its own colors.
private enum AppTheme: String, CaseIterable {
    case system
    case light
    case dark
    case blue

    var label: String {
        switch self {
        case .system: return localized("settings.theme.system")
        case .light: return localized("settings.theme.light")
        case .dark: return localized("settings.theme.dark")
        case .blue: return localized("settings.theme.blue")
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

// Which slide-up overlay is currently shown, if any.
private enum IOSOverlayPane {
    case history
    case rounding
    case vat
    case tip
    /// Measure mode's result unit and precision (#139).
    case unit
}

// Coarse layout buckets that drive metric selection below.
private enum IOSLayoutMode {
    case phonePortrait
    case phoneLandscape
    case padWide
}

/// How an iPhone Duo's inner display is being held (#132). Folded, or on any
/// other iPhone, there is no fold on screen.
private enum IOSFoldPosture {
    case none
    /// Fold down the middle: history on the left half, the calculator on the
    /// right.
    case book
    /// Fold across the middle: the display on the top half, the keypad on the
    /// bottom.
    case tabletop
}

/// The halves of a display that shows two calculators side by side, the
/// iPhone Duo's inner display in book position (#168).
private enum DuoHalf {
    case left, right
}

private enum IOSDeviceFamily {
    case phone
    case pad
}

// Precomputed sizing values for one layout mode. Centralizing the magic numbers
// here keeps the view body declarative and avoids recomputing them per frame.
/// Applies the Text Size setting (#148) to everything below it: Settings,
/// history, panes and the display all read Dynamic Type, so overriding it here
/// scales them the way the system's own larger text does. Key sizes come from
/// the layout metrics, so they stay put. Following the system leaves the
/// environment alone. Transforming the value rather than branching keeps the
/// view's identity, so changing the size never resets the calculator.
private struct AppTextSizeModifier: ViewModifier {
    @AppStorage(TextSizePreference.storageKey) private var storedTextSize = TextSizePreference.system.rawValue

    func body(content: Content) -> some View {
        let override = TextSizePreference(storedValue: storedTextSize).dynamicTypeSize
        content.transformEnvironment(\.dynamicTypeSize) { size in
            if let override {
                size = override
            }
        }
    }
}

private extension View {
    func appTextSize() -> some View {
        modifier(AppTextSizeModifier())
    }
}

private struct IOSLayoutMetrics {
    static let minimumPadWindowSize = CGSize(width: 340, height: 440)
    /// Left clear over the iPhone Duo's fold, so nothing sits on the crease.
    /// Book: the room kept either side of the fold, 20 pt each, the same
    /// margin the calculators keep from the display's edges (#168).
    static let foldGap: CGFloat = 40
    static let defaultPadWindowSize = minimumPadWindowSize

    let isPadWindow: Bool
    let mode: IOSLayoutMode
    let size: CGSize
    let outerPadding: CGFloat
    /// The leading margin of a page: on the iPhone Duo's front display it
    /// matches the 20 pt the top and the bottom keep, while the trailing
    /// side keeps `outerPadding` to the rail's strip (#168).
    let outerLeadingPadding: CGFloat
    let innerHorizontalPadding: CGFloat
    let topPadding: CGFloat
    let bottomPadding: CGFloat
    let contentTopPadding: CGFloat
    let contentBottomPadding: CGFloat
    let sectionSpacing: CGFloat
    let headerSpacing: CGFloat
    let gridSpacing: CGFloat
    let memorySpacing: CGFloat
    let headerHeight: CGFloat
    let headerButtonSize: CGFloat
    let headerIconFontSize: CGFloat
    let headerCornerRadius: CGFloat
    let titleFontSize: CGFloat
    let displayHeight: CGFloat
    let displaySpacing: CGFloat
    let expressionFontSize: CGFloat
    let displayFontSize: CGFloat
    let displayHorizontalPadding: CGFloat
    let displayVerticalPadding: CGFloat
    let memoryHeight: CGFloat
    let memoryFontSize: CGFloat
    let buttonHeight: CGFloat
    let buttonFontSize: CGFloat
    let buttonCornerRadius: CGFloat
    let surfaceCornerRadius: CGFloat
    let historyPanelWidth: CGFloat
    let overlayPanelWidth: CGFloat
    let panelSpacing: CGFloat
    let panelItemSpacing: CGFloat
    let panelHorizontalPadding: CGFloat
    let panelVerticalPadding: CGFloat
    let panelTilePadding: CGFloat
    let panelTileCornerRadius: CGFloat
    let panelPrimaryFontSize: CGFloat
    let panelSecondaryFontSize: CGFloat
    let minimumButtonHeight: CGFloat
    let pageIndicatorDotSize: CGFloat
    let pageIndicatorSpacing: CGFloat
    let pageIndicatorVerticalSpacing: CGFloat
    let usesTitlebarHeader: Bool
    let usesInlineLandscapeHistory: Bool
    let foldPosture: IOSFoldPosture
    /// Extra room from the screen's edges and rounded corners for a phone in
    /// landscape with no safe area on one side, such as the iPhone Duo's front
    /// display, whose camera is on the other side (#132). Other iPhones have
    /// insets on both sides in landscape and get none.
    let landscapeCornerInsets: EdgeInsets
    /// Book: where the calculator starts, from the leading safe-area edge.
    let foldCalculatorMinX: CGFloat
    /// Tabletop: where the fold falls in the layout (the safe area), and how
    /// tall the bottom half is, for the panes that must stay below it.
    let foldLayoutY: CGFloat
    let foldBottomHalfHeight: CGFloat
    /// Book: how wide the calculator half is, from `foldCalculatorMinX`.
    let foldRightHalfWidth: CGFloat
    /// Book: the safe areas either side of the layout, for the second
    /// calculator's geometry below.
    let foldLeadingInset: CGFloat
    let foldTrailingInset: CGFloat
    let titlebarLeadingInset: CGFloat
    let usesAdaptiveScaling: Bool
    /// The iPad in landscape (#172): the rail's column at the trailing edge,
    /// the width of each of two calculators side by side and the gap
    /// between them.
    let padRailWidth: CGFloat
    let padHalfCalculatorWidth: CGFloat
    let padHalfGap: CGFloat
    /// The narrowest calculator supported: the iPhone SE's, 375 pt less its
    /// margins. Two calculators show only where each gets at least this.
    static let minimumCalculatorWidth: CGFloat = 351
    static let minimumCalculatorHeight: CGFloat = 560

    init(
        size: CGSize,
        safeAreaInsets: EdgeInsets,
        horizontalSizeClass: UserInterfaceSizeClass?,
        deviceFamily: IOSDeviceFamily,
        isLandscapePresentation: Bool,
        screenReferenceSize: CGSize,
        showsTwoCalculators: Bool = false
    ) {
        let isGeometryLandscape = size.width > size.height
        let landscapeScreenWidth = max(screenReferenceSize.width, screenReferenceSize.height)
        let landscapeScreenHeight = min(screenReferenceSize.width, screenReferenceSize.height)
        let isNarrowLandscapePadWindow = deviceFamily == .pad && isLandscapePresentation && size.width <= landscapeScreenWidth * 0.5
        let usesWidePadLayout = deviceFamily == .pad && isLandscapePresentation && !isNarrowLandscapePadWindow
        let isFullScreenWidePadLayout = usesWidePadLayout
            && size.width >= landscapeScreenWidth * 0.97
            && size.height >= landscapeScreenHeight * 0.97
        isPadWindow = deviceFamily == .pad
        self.size = size
        let pageIndicatorReserve: CGFloat = isPadWindow ? 18 : 0

        // The Duo's inner display, unfolded, is about 1.4:1, and each half of it
        // is a phone-shaped calculator laid out as on the front display.
        let fullWidth = size.width + safeAreaInsets.leading + safeAreaInsets.trailing
        let fullHeight = size.height + safeAreaInsets.top + safeAreaInsets.bottom
        // Only a display at least 600 points across its short side unfolds:
        // the Duo's inner display is 669, its front display 466, and the
        // largest iPhone 440.
        let isUnfoldedDisplay = deviceFamily == .phone && min(fullWidth, fullHeight) >= 600
        if isUnfoldedDisplay && isGeometryLandscape && size.width < size.height * 1.7 {
            foldPosture = .book
        } else if isUnfoldedDisplay && !isGeometryLandscape && size.height < size.width * 1.7 {
            foldPosture = .tabletop
        } else {
            foldPosture = .none
        }
        foldCalculatorMinX = fullWidth / 2 - safeAreaInsets.leading + Self.foldGap / 2
        foldLayoutY = fullHeight / 2 - safeAreaInsets.top
        foldBottomHalfHeight = fullHeight / 2 - Self.foldGap / 2
        foldRightHalfWidth = size.width - foldCalculatorMinX
        foldLeadingInset = safeAreaInsets.leading
        foldTrailingInset = safeAreaInsets.trailing

        if deviceFamily == .phone && isGeometryLandscape && min(safeAreaInsets.leading, safeAreaInsets.trailing) < 12 {
            landscapeCornerInsets = EdgeInsets(
                top: max(0, 12 - safeAreaInsets.top),
                leading: max(0, 16 - safeAreaInsets.leading),
                bottom: max(0, 10 - safeAreaInsets.bottom),
                trailing: max(0, 16 - safeAreaInsets.trailing)
            )
        } else {
            landscapeCornerInsets = EdgeInsets()
        }

        if foldPosture != .none {
            mode = .phonePortrait
        } else if usesWidePadLayout {
            mode = .padWide
        } else if isGeometryLandscape && !isPadWindow {
            mode = .phoneLandscape
        } else {
            mode = .phonePortrait
        }

        switch mode {
        case .phonePortrait:
            // The iPhone Duo's displays keep a strip past the trailing safe
            // area for the status ring and the rail, see `usesTrailingRail`.
            let hasTrailingStrip = !isPadWindow && foldPosture != .tabletop && safeAreaInsets.trailing >= 58
            // The keypad stops short of the Duo's strip by the margin the
            // buttons keep anyway; the body keeps 20 pt from the top, the
            // bottom and the leading edge or the fold (#132, #168).
            outerPadding = isPadWindow ? max(14, safeAreaInsets.leading + 14) : 12
            outerLeadingPadding = hasTrailingStrip && foldPosture == .none ? 20 : outerPadding
            innerHorizontalPadding = 0
            // Book: no status bar runs along the top of the Duo's inner display,
            // so leave room for its rounded corners (#132).
            topPadding = isPadWindow ? 8 : (hasTrailingStrip ? 14 : (foldPosture == .book ? max(16, 24 - safeAreaInsets.top) : 0))
            bottomPadding = isPadWindow ? max(8, safeAreaInsets.bottom + 2) : (hasTrailingStrip ? 14 : 8)
            contentTopPadding = 6
            contentBottomPadding = 6
            sectionSpacing = 12
            headerSpacing = isPadWindow ? 14 : 10
            gridSpacing = 8
            memorySpacing = 6
            headerHeight = isPadWindow ? 56 : 52
            headerButtonSize = isPadWindow ? 51 : 50
            headerIconFontSize = isPadWindow ? 26 : 24
            headerCornerRadius = 10
            titleFontSize = isPadWindow ? 23 : 27
            let availableHeight = max(size.height - topPadding - bottomPadding - contentTopPadding - contentBottomPadding, isPadWindow ? 320 : 480)
            displayHeight = min(max(availableHeight * 0.15, isPadWindow ? 72 : 96), isPadWindow ? 116 : 132)
            displaySpacing = 6
            expressionFontSize = 15
            displayFontSize = min(max(availableHeight * 0.072, isPadWindow ? 34 : 42), 56)
            displayHorizontalPadding = 14
            displayVerticalPadding = 10
            let rowBudget = max(availableHeight - headerHeight - displayHeight - sectionSpacing * 3 - gridSpacing * 5 - pageIndicatorReserve, isPadWindow ? 138 : 252)
            let unit = rowBudget / 6.78
            memoryHeight = min(max(unit * 0.72, isPadWindow ? 22 : 28), 38)
            memoryFontSize = min(max(unit * 0.38, isPadWindow ? 12 : 14), 19)
            buttonHeight = min(max(unit, isPadWindow ? 28 : 42), 78)
            buttonFontSize = min(max(unit * 0.42, isPadWindow ? 17 : 20), 30)
            buttonCornerRadius = min(max(unit * 0.28, 14), 24)
            surfaceCornerRadius = 24
            // Book: history runs from the page's edge to just short of the fold.
            historyPanelWidth = foldPosture == .book
                ? max(foldCalculatorMinX - Self.foldGap - outerPadding, 0)
                : 0
            overlayPanelWidth = min(max(size.width - outerPadding * 2, 280), 460)
            panelSpacing = 12
            panelItemSpacing = 8
            panelHorizontalPadding = 10
            panelVerticalPadding = 10
            panelTilePadding = 8
            panelTileCornerRadius = 12
            panelPrimaryFontSize = 16
            panelSecondaryFontSize = 12
            minimumButtonHeight = isPadWindow ? 24 : 34
            pageIndicatorDotSize = 7
            pageIndicatorSpacing = 8
            pageIndicatorVerticalSpacing = isPadWindow ? 10 : sectionSpacing
            padRailWidth = 0
            padHalfGap = 0
            padHalfCalculatorWidth = 0
            usesTitlebarHeader = isPadWindow
            // Two calculators side by side each get the history button and
            // the overlay instead, as on a single portrait calculator (#168).
            usesInlineLandscapeHistory = foldPosture == .book && !showsTwoCalculators
            titlebarLeadingInset = isPadWindow ? 84 : 0
            usesAdaptiveScaling = isPadWindow
        case .phoneLandscape:
            outerPadding = isPadWindow ? max(14, safeAreaInsets.leading + 14) : 10
            outerLeadingPadding = outerPadding
            innerHorizontalPadding = 0
            topPadding = isPadWindow ? 6 : 8
            bottomPadding = isPadWindow ? max(8, safeAreaInsets.bottom + 8) : 8
            contentTopPadding = 0
            contentBottomPadding = 0
            sectionSpacing = 8
            headerSpacing = 8
            gridSpacing = 6
            memorySpacing = 4
            headerHeight = isPadWindow ? 34 : 34
            headerButtonSize = isPadWindow ? 30 : 30
            headerIconFontSize = isPadWindow ? 14 : 14
            headerCornerRadius = 7
            titleFontSize = isPadWindow ? 18 : 17
            let historyWidth = min(max(size.width * 0.31, 185), 250)
            historyPanelWidth = historyWidth
            let availableHeight = max(size.height - topPadding - bottomPadding, isPadWindow ? 250 : 260)
            displayHeight = min(max(availableHeight * 0.18, isPadWindow ? 54 : 62), 88)
            displaySpacing = 3
            expressionFontSize = 12
            displayFontSize = min(max(availableHeight * 0.095, isPadWindow ? 24 : 28), 44)
            displayHorizontalPadding = 12
            displayVerticalPadding = 8
            let rowBudget = max(availableHeight - headerHeight - displayHeight - sectionSpacing * 3 - gridSpacing * 5 - pageIndicatorReserve, isPadWindow ? 120 : 150)
            let unit = rowBudget / 6.72
            memoryHeight = min(max(unit * 0.70, isPadWindow ? 18 : 20), 28)
            memoryFontSize = min(max(unit * 0.42, 10), 15)
            buttonHeight = min(max(unit, isPadWindow ? 22 : 28), 48)
            buttonFontSize = min(max(unit * 0.50, isPadWindow ? 14 : 16), 24)
            buttonCornerRadius = min(max(unit * 0.26, 10), 18)
            surfaceCornerRadius = 20
            overlayPanelWidth = historyWidth
            panelSpacing = 8
            panelItemSpacing = 6
            panelHorizontalPadding = 8
            panelVerticalPadding = 8
            panelTilePadding = 7
            panelTileCornerRadius = 10
            panelPrimaryFontSize = 14
            panelSecondaryFontSize = 11
            minimumButtonHeight = isPadWindow ? 20 : 24
            pageIndicatorDotSize = 6
            pageIndicatorSpacing = 6
            pageIndicatorVerticalSpacing = isPadWindow ? 1 : sectionSpacing
            padRailWidth = 0
            padHalfGap = 0
            padHalfCalculatorWidth = 0
            usesTitlebarHeader = isPadWindow
            usesInlineLandscapeHistory = !isPadWindow
            titlebarLeadingInset = isPadWindow ? 54 : 0
            usesAdaptiveScaling = isPadWindow
        case .padWide:
            outerPadding = max(18, safeAreaInsets.leading + 12)
            outerLeadingPadding = outerPadding
            innerHorizontalPadding = 0
            topPadding = safeAreaInsets.top + (isFullScreenWidePadLayout ? 10 : 0)
            bottomPadding = max(14, safeAreaInsets.bottom + 14)
            contentTopPadding = 0
            contentBottomPadding = 0
            sectionSpacing = 14
            headerSpacing = 18
            gridSpacing = 10
            memorySpacing = 8
            headerHeight = 58
            headerButtonSize = 54
            headerIconFontSize = 26
            headerCornerRadius = 9
            titleFontSize = 22
            let availableHeight = max(size.height - topPadding - bottomPadding, 320)
            displayHeight = min(max(availableHeight * 0.15, 82), 156)
            displaySpacing = 6
            expressionFontSize = 16
            displayFontSize = min(max(availableHeight * 0.068, 34), 62)
            displayHorizontalPadding = 16
            displayVerticalPadding = 12
            let rowBudget = max(availableHeight - headerHeight - displayHeight - sectionSpacing * 3 - gridSpacing * 5 - pageIndicatorReserve, 120)
            let unit = rowBudget / 6.85
            memoryHeight = min(max(unit * 0.68, 24), 42)
            memoryFontSize = min(max(unit * 0.34, 12), 20)
            buttonHeight = min(max(unit, 32), 82)
            buttonFontSize = min(max(unit * 0.38, 16), 32)
            buttonCornerRadius = min(max(unit * 0.24, 16), 24)
            surfaceCornerRadius = 26
            historyPanelWidth = min(max(size.width * 0.275, 225), 375)
            padRailWidth = headerButtonSize + 18
            // The two calculators stand as far apart as the rail is wide.
            padHalfGap = padRailWidth
            padHalfCalculatorWidth = max(0, (size.width - outerPadding * 2 - padRailWidth - padHalfGap) / 2)
            // The panes are as wide as the calculator they open over: the
            // half, or the one beside the history column (#172).
            overlayPanelWidth = showsTwoCalculators
                ? padHalfCalculatorWidth
                : max(0, size.width - padRailWidth - outerPadding * 3 - historyPanelWidth)
            panelSpacing = 14
            panelItemSpacing = 10
            panelHorizontalPadding = 12
            panelVerticalPadding = 12
            panelTilePadding = 10
            panelTileCornerRadius = 14
            panelPrimaryFontSize = 17
            panelSecondaryFontSize = 13
            minimumButtonHeight = 40
            pageIndicatorDotSize = 7
            pageIndicatorSpacing = 8
            pageIndicatorVerticalSpacing = sectionSpacing
            usesTitlebarHeader = false
            usesInlineLandscapeHistory = !showsTwoCalculators
            titlebarLeadingInset = 0
            usesAdaptiveScaling = false
        }
    }

    /// The iPad in landscape with room for two calculators no smaller than
    /// the smallest iPhone's (#172): full screen on every iPad, not the
    /// narrower Split View and Stage Manager windows.
    var supportsTwoCalculators: Bool {
        mode == .padWide
            && padHalfCalculatorWidth >= Self.minimumCalculatorWidth
            && size.height - topPadding - bottomPadding >= Self.minimumCalculatorHeight
    }

    /// Two calculators side by side, on the Duo's inner display or the iPad:
    /// where each starts, how wide it is, and where the background changes
    /// from the left one's colour to the right one's, from the window's
    /// leading edge (#168, #172).
    var sideBySideCalculatorWidth: CGFloat {
        mode == .padWide ? padHalfCalculatorWidth : foldKeypadWidth
    }

    var sideBySideLeftCalculatorMinX: CGFloat {
        mode == .padWide ? outerPadding : foldLeftCalculatorLeadingPadding
    }

    var sideBySideRightCalculatorMinX: CGFloat {
        mode == .padWide ? outerPadding + padHalfCalculatorWidth + padHalfGap : foldCalculatorMinX
    }

    var sideBySideLeftHalfTrailingPadding: CGFloat {
        mode == .padWide ? padHalfGap / 2 : foldLeftCalculatorTrailingPadding
    }

    var sideBySideRightHalfLeadingPadding: CGFloat {
        mode == .padWide ? padHalfGap / 2 : 0
    }

    var sideBySideDividerX: CGFloat {
        foldLeadingInset + (mode == .padWide ? outerPadding + padHalfCalculatorWidth + padHalfGap / 2 : foldDividerX)
    }

    func buttonHeight(for availableHeight: CGFloat) -> CGFloat {
        let spacingTotal = gridSpacing * 5
        let fittedHeight = (max(availableHeight, spacingTotal + 6) - spacingTotal) / 6
        return min(buttonHeight, max(minimumButtonHeight, fittedHeight))
    }

    /// How much larger than the base sizes the display text can be drawn with
    /// `contentHeight` of room (#136).
    func displayFontSizes(contentHeight: CGFloat, contentWidth: CGFloat, textScale: CGFloat) -> DisplayTextSizing.FontSizes {
        DisplayTextSizing.fontSizes(
            contentHeight: contentHeight,
            contentWidth: contentWidth,
            baseResultFontSize: displayFontSize,
            baseOperationFontSize: expressionFontSize,
            spacing: displaySpacing,
            textScale: textScale
        )
    }

    var keypadHeight: CGFloat {
        buttonHeight * 6 + gridSpacing * 5
    }

    var pageIndicatorHeight: CGFloat {
        pageIndicatorDotSize
    }

    var preferredSurfaceHeight: CGFloat {
        contentTopPadding
        + headerHeight
        + displayHeight
        + memoryHeight
        + 10
        + keypadHeight
        + pageIndicatorHeight
        + sectionSpacing * 4
        + contentBottomPadding
    }

    func surfaceScaleFactor(for availableHeight: CGFloat) -> CGFloat {
        guard usesAdaptiveScaling, preferredSurfaceHeight > 0 else { return 1 }
        return min(1, max(0.58, availableHeight / preferredSurfaceHeight))
    }

    var usesBottomOverlaySheet: Bool {
        mode != .padWide
    }

    var usesLandscapeNavigationRail: Bool {
        mode == .phoneLandscape || mode == .padWide
    }

    var bottomOverlayPanelHeight: CGFloat {
        keypadHeight + sectionSpacing
    }

    var overlayBottomPadding: CGFloat {
        switch mode {
        case .phonePortrait:
            return contentBottomPadding
        case .phoneLandscape, .padWide:
            return bottomPadding
        }
    }

    var showsHistoryButton: Bool {
        !usesInlineLandscapeHistory
    }

    /// Book with two calculators (#168): the keypad width both share, the
    /// right calculator's less its outer padding.
    var foldKeypadWidth: CGFloat {
        max(0, min(foldRightHalfWidth, foldCalculatorMinX - Self.foldGap) - outerPadding)
    }

    /// Book with two calculators (#168): where the right calculator's colour
    /// starts. The right calculator keeps its place by the fold and its keys
    /// get the same room on the left as on the right, where the outer padding
    /// and the safe area reserved at the display's edge lie, so the divider is
    /// left of the fold rather than on it.
    var foldDividerX: CGFloat {
        max(foldCalculatorMinX - outerPadding - foldTrailingInset, foldKeypadWidth)
    }

    /// Book with two calculators (#168): the left calculator's keys sit
    /// centred between the display's leading edge and the divider.
    var foldLeftCalculatorLeadingPadding: CGFloat {
        max(0, (foldDividerX - foldLeadingInset - foldKeypadWidth) / 2)
    }

    var foldLeftCalculatorTrailingPadding: CGFloat {
        max(0, foldDividerX - foldKeypadWidth - foldLeftCalculatorLeadingPadding)
    }

    /// The iPhone Duo keeps a strip beyond the trailing safe area on both
    /// its displays, with the time and the status ring around the camera at
    /// its top. The header buttons go there, in a rail under the ring, and
    /// the header row goes, giving the display its height: on the inner
    /// display's right calculator in book position, and on the front
    /// display. Other iPhones have no such strip, and the iPad and the
    /// landscape layouts keep their own controls (#168).
    var usesTrailingRail: Bool {
        mode == .phonePortrait && !isPadWindow && foldPosture != .tabletop
            && foldTrailingInset >= headerButtonSize + 8
    }

    /// Where the rail starts: below the time and the status ring, which
    /// sit lower on the front display than on the inner one (measured on
    /// the iOS 27 simulator).
    var trailingRailTopInset: CGFloat {
        foldPosture == .book ? 112 : 168
    }

    /// The ring's centre, from the safe area's trailing edge; the rail's
    /// buttons line up under it.
    static let trailingRailCentreInset: CGFloat = 36

    var usesOverlayHistory: Bool {
        !usesInlineLandscapeHistory
    }

    var overlayAlignment: Alignment {
        mode == .padWide ? .bottomTrailing : .bottom
    }
}

private extension EnterCalcIOSView {
    func syncSystemSettingsMetadata() {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [
            "settings.haptics.disabled": false,
            "settings.reduceMotion.enabled": false
        ])

        if defaults.object(forKey: "settings.haptics.disabled") == nil,
           let legacyUsesActionHaptics = defaults.object(forKey: "settings.haptics.actions") as? Bool {
            defaults.set(!legacyUsesActionHaptics, forKey: "settings.haptics.disabled")
            defaults.removeObject(forKey: "settings.haptics.actions")
        }

        if defaults.object(forKey: "settings.reduceMotion.enabled") == nil {
    #if canImport(UIKit)
            defaults.set(UIAccessibility.isReduceMotionEnabled, forKey: "settings.reduceMotion.enabled")
    #else
            defaults.set(false, forKey: "settings.reduceMotion.enabled")
    #endif
        }

        defaults.set(systemSettingsVersionString(), forKey: "settings.about.version")
        CalculatorScreenSettingsPersistence.removeRetiredKeys(from: defaults)
    }

    // Read once and cached: this is consulted on every key press, and it was
    // re-registering a defaults domain and doing several dictionary lookups
    // each time. The value only changes from Settings, which posts a change
    // notification, so there is nothing to poll for.
    func actionHapticsDisabled() -> Bool {
        IOSHapticsPreference.shared.isDisabled
    }

    func systemSettingsVersionString() -> String {
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !version.isEmpty {
            return version
        }

        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           !version.isEmpty {
            return version
        }

        return "Version unavailable"
    }

    func normalizePreferredLanguageIfNeeded() {
        if isDefaultLocalizationSelection(preferredLanguage) {
            return
        }

        let resolvedCode = resolvedLocalizationCode(for: preferredLanguage)
        if preferredLanguage != resolvedCode {
            preferredLanguage = resolvedCode
        }
    }

    func availableLanguageOptions() -> [LanguageOption] {
        let resolvedDefaultCode = resolvedLocalizationCode()
        let defaultOption = LanguageOption(
            code: defaultLocalizationSelectionCode,
            displayName: String(
                format: localized("settings.language.defaultOption"),
                localizationDisplayName(for: resolvedDefaultCode)
            )
        )

        let explicitOptions = supportedLocalizationCodes().map { code in
            LanguageOption(code: code, displayName: localizationDisplayName(for: code).capitalized)
        }.sorted { $0.displayName < $1.displayName }

        return [defaultOption] + explicitOptions
    }

    func applyLanguage(_ code: String, refreshing calculatorViewModel: CalculatorViewModel? = nil) {
        languageOverrideBundle = isDefaultLocalizationSelection(code) ? nil : localizationBundle(for: code)
        (calculatorViewModel ?? viewModel).refreshLocalization()
    }
}

private extension View {
    @ViewBuilder
    func iPadWindowMinimumSize() -> some View {
#if canImport(UIKit)
        if UIDevice.current.userInterfaceIdiom == .pad {
            frame(
                minWidth: IOSLayoutMetrics.minimumPadWindowSize.width,
                minHeight: IOSLayoutMetrics.minimumPadWindowSize.height
            )
        } else {
            self
        }
#else
        self
#endif
    }

    @ViewBuilder
    func onIOSDeviceOrientationChange(perform action: @escaping () -> Void) -> some View {
#if canImport(UIKit)
        onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            action()
        }
#else
        self
#endif
    }

    @ViewBuilder
    func onValueChange<Value: Equatable>(of value: Value, perform action: @escaping (Value) -> Void) -> some View {
        if #available(iOS 17, macOS 14, *) {
            onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            onChange(of: value) { newValue in
                action(newValue)
            }
        }
    }
}

// Data model for one keypad button: its label, role, the action it performs on
// the view model, and how many grid columns it spans. Static factories keep the
// keypad layout definitions terse.
private struct IOSCalcButton {
    enum Kind {
        case digit, operation, function, equals
    }

    let title: String
    let kind: Kind
    let action: (CalculatorViewModel) -> Void
    let columnSpan: Int
    /// Drawn instead of `title` when the assigned function is an SF Symbol.
    var symbolName: String? = nil
    /// Set when the user can reassign this key by pressing and holding it.
    var slot: CalculatorFunctionSlot? = nil
    /// The function this key runs, when it comes from a slot.
    var function: CalculatorFunctionKey? = nil
    /// Overrides the title as the VoiceOver label, so a reassigned key
    /// announces the function's name rather than its glyph.
    var accessibilityLabel: String? = nil

    static func digit(_ title: String) -> IOSCalcButton {
        IOSCalcButton(title: title, kind: .digit, action: { $0.inputDigit(title) }, columnSpan: 1)
    }

    static func decimal() -> IOSCalcButton {
        IOSCalcButton(title: ".", kind: .digit, action: { $0.inputDecimal() }, columnSpan: 1)
    }

    static func operation(_ title: String, action: @escaping (CalculatorViewModel) -> Void) -> IOSCalcButton {
        IOSCalcButton(title: title, kind: .operation, action: action, columnSpan: 1)
    }

    static func function(_ title: String, action: @escaping (CalculatorViewModel) -> Void) -> IOSCalcButton {
        IOSCalcButton(title: title, kind: .function, action: action, columnSpan: 1)
    }

    static func equals(title: String = "⏎", columnSpan: Int = 1) -> IOSCalcButton {
        IOSCalcButton(title: title, kind: .equals, action: { $0.evaluate() }, columnSpan: max(1, columnSpan))
    }

    /// A keypad key whose function the user chose. `action` is unused — the
    /// keypad routes these through the view's function dispatcher, because
    /// some functions (rounding) need more than the view model.
    static func configurable(
        slot: CalculatorFunctionSlot,
        function: CalculatorFunctionKey,
        currencySymbol: String,
        accessibilityLabel: String
    ) -> IOSCalcButton {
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
            title = currencySymbol
            symbolName = nil
        case .asset:
            title = ""
            symbolName = nil
        }

        return IOSCalcButton(
            title: title,
            kind: .function,
            action: { _ in },
            columnSpan: 1,
            symbolName: symbolName,
            slot: slot,
            function: function,
            accessibilityLabel: accessibilityLabel
        )
    }

    private static let highlightedTitles: Set<String> = []
    private static let gradientTitles: Set<String> = []

    func backgroundStyle(palette: Palette) -> AnyShapeStyle {
        switch kind {
        case .digit:
            return AnyShapeStyle(palette.buttonNumber)
        case .operation:
            return AnyShapeStyle(palette.buttonOperation)
        case .function:
            return AnyShapeStyle(palette.buttonFunction)
        case .equals:
            return AnyShapeStyle(palette.accentGradient)
        }
    }

    func foregroundColor(palette: Palette) -> Color {
        switch kind {
        case .digit, .function:
            return palette.textPrimary
        case .operation:
            return palette.textPrimary
        case .equals:
            return palette.accentText
        }
    }
}

// Model for a button in the secondary action row. Which function it runs is
// the user's choice (#67), so it carries the slot as well as the function.
/// A unit-row key's identity: its slot and the screen's language, so a
/// language change redraws the key with its new label.
private struct UnitRowKey: Hashable {
    let slot: CalculatorFunctionSlot
    let language: String
}

private struct IOSActionRowButton {
    let slot: CalculatorFunctionSlot
    let function: CalculatorFunctionKey
}

// Compact icon button for the action row. Plays a brief scale "pop" on press
// unless Reduce Motion is enabled.
private struct IOSCompactActionButton: View {
    let button: IOSActionRowButton
    let accessibilityLabel: String
    let currencySymbol: String
    let changeActionName: String
    let holdHint: String
    let palette: Palette
    let height: CGFloat
    let reduceMotionEnabled: Bool
    let isConfigurable: Bool
    /// Shown in the accent colour while the mode it toggles is on: the
    /// currency key in Currency mode, since All Clear does not leave it.
    var isHighlighted: Bool = false
    /// Always drawn in the accent colour, without being "selected": the
    /// Measure-mode unit row (#139), so it stands apart from the action row.
    var isAccent: Bool = false
    let pressFeedback: () -> Void
    let action: () -> Void
    let onChooserOpen: (CalculatorFunctionSlot, CGRect, Bool) -> Void
    let onChooserDrag: (CGPoint) -> Void
    let onChooserRelease: () -> Void
    // Title 2's default point size, not 1.0: see displayDynamicTypePointSize.
    @ScaledMetric(relativeTo: .title2) private var controlDynamicTypePointSize: CGFloat = 22
    private var controlDynamicTypeScale: CGFloat { controlDynamicTypePointSize / 22 }
    @State private var suppressesTap: Bool = false
    @State private var globalFrame: CGRect = .zero
    @State private var pressPopScale: CGFloat = 1.0
    @State private var pointerIsDown: Bool = false
    @State private var pressPopGeneration: Int = 0
    private static let popGrowDuration: TimeInterval = 0.05
    private static let popSpringResponse: Double = 0.18
    private static let popSpringDamping: Double = 0.62
    private var cornerRadius: CGFloat { min(max(height * 0.28, 6), 12) }

    /// The folded-down corner marking a key whose function can be changed.
    private var ear: CGFloat {
        isConfigurable ? FunctionKeyEar.size(forKeyHeight: height, isActionRow: true) : 0
    }

    private var keyShape: FunctionKeyShape {
        FunctionKeyShape(cornerRadius: cornerRadius, ear: ear)
    }

    var body: some View {
        Button {
            // The same press that opened the chooser must not also run the
            // function it is about to replace.
            guard !suppressesTap else { return }
            // Result first, feedback second — see IOSKeypadButton.handleTap.
            action()
            pressFeedback()
        } label: {
            FunctionKeyGlyph(
                function: button.function,
                currencySymbol: currencySymbol,
                fontSize: boundedIconFontSize,
                color: labelColor
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(keyShape)
            .scaleEffect(reduceMotionEnabled ? 1.0 : pressPopScale)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityHint(isConfigurable ? Text(holdHint) : Text(""))
        .accessibilityActions {
            // Only a configurable key offers the action, so VoiceOver never
            // lists one that would do nothing.
            if isConfigurable {
                Button(changeActionName) { onChooserOpen(button.slot, globalFrame, false) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(keyShape)
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { globalFrame = proxy.frame(in: .global) }
                    .onChange(of: proxy.frame(in: .global)) { _, updated in globalFrame = updated }
            }
        )
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !reduceMotionEnabled else { return }
                    guard !pointerIsDown else { return }
                    pointerIsDown = true
                    triggerPressPopAnimation()
                }
                .onEnded { _ in
                    pointerIsDown = false
                }
        )
        .functionKeyHold(
            slot: button.slot,
            isEnabled: isConfigurable,
            suppressesTap: $suppressesTap,
            onOpen: { slot, anchor in onChooserOpen(slot, anchor, true) },
            onDrag: onChooserDrag,
            onRelease: onChooserRelease
        )
        .background(
            keyShape
                .fill(fill)
        )
        .accessibilityAddTraits(isHighlighted ? [.isSelected] : [])
        .clipShape(keyShape)
        .functionKeyEar(cornerRadius: cornerRadius, ear: ear, color: isLit ? palette.accentText.opacity(0.3) : palette.functionKeyEar)
        .frame(height: height)
    }

    /// Unit keys (`isAccent`) and a lit mode key take the theme's accent:
    /// the blue gradient on Dark and Light, the white one on Blue.
    private var isLit: Bool { isHighlighted || isAccent }

    private var fill: AnyShapeStyle {
        isLit ? AnyShapeStyle(palette.accentGradient) : AnyShapeStyle(palette.buttonFunction)
    }

    private var labelColor: Color {
        isLit ? palette.accentText : palette.textPrimary
    }

    private var boundedIconFontSize: CGFloat {
        let baseSize = min(max(height * 0.55, 12), 20)
        let maxSize = max(baseSize, height * 0.82)
        return min(max(baseSize, baseSize * controlDynamicTypeScale), maxSize)
    }

    private func triggerPressPopAnimation() {
        guard !reduceMotionEnabled else {
            pressPopScale = 1.0
            return
        }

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
}

// Renders a single keypad key from its IOSCalcButton model, including custom
// glyph layouts (e.g. the sign and reciprocal symbols) and operator reveal
// animation.
private struct IOSKeypadButton: View {
    let button: IOSCalcButton
    let palette: Palette
    let metrics: IOSLayoutMetrics
    let buttonHeight: CGFloat
    let pressFeedback: (IOSCalcButton.Kind) -> Void
    let action: () -> Void
    let reduceMotionEnabled: Bool
    var isConfigurable: Bool = false
    var changeActionName: String = ""
    var holdHint: String = ""
    var onChooserOpen: ((CalculatorFunctionSlot, CGRect, Bool) -> Void)? = nil
    var onChooserDrag: ((CGPoint) -> Void)? = nil
    var onChooserRelease: (() -> Void)? = nil
    // Title 2's default point size, not 1.0: see displayDynamicTypePointSize.
    @ScaledMetric(relativeTo: .title2) private var controlDynamicTypePointSize: CGFloat = 22
    private var controlDynamicTypeScale: CGFloat { controlDynamicTypePointSize / 22 }
    var operatorRevealProgress: Double = 0.0
    var operatorAnimFadeOpacity: Double = 1.0
    /// Accent fill while the mode this key toggles is on (the currency key in
    /// Currency mode).
    var isHighlighted: Bool = false
    @State private var isPressed: Bool = false
    @State private var touchCancelledBySwipe: Bool = false
    @State private var shimmerProgress: CGFloat = 0
    @State private var shimmerVisible: Bool = false
    @State private var pressPopScale: CGFloat = 1.0
    @State private var pressPopGeneration: Int = 0
    @State private var suppressesTap: Bool = false
    @State private var globalFrame: CGRect = .zero
    private static let popGrowDuration: TimeInterval = 0.05
    private static let popSpringResponse: Double = 0.18
    private static let popSpringDamping: Double = 0.62

    // Reveal order from bottom (+) to top (÷): +→0, −→1, ×→2, ÷→3
    private static let operatorRevealOrder: [String: Int] = ["+": 0, "−": 1, "×": 2, "÷": 3]
    private static let pressedScale: CGFloat = 0.97

    private var isEqualsButton: Bool { button.kind == .equals }
    private var scaledCornerRadius: CGFloat {
        let baseHeight = max(metrics.buttonHeight, 1)
        let scale = buttonHeight / baseHeight
        return min(metrics.buttonCornerRadius, max(8, metrics.buttonCornerRadius * scale))
    }
    var body: some View {
        GeometryReader { geometry in
            buttonSurface
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(keyShape)
                .gesture(pressGesture(in: geometry.size))
                .background(
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear { globalFrame = proxy.frame(in: .global) }
                            .onChange(of: proxy.frame(in: .global)) { _, updated in globalFrame = updated }
                    }
                )
                .modifier(
                    OptionalFunctionKeyHold(
                        slot: configurableSlot,
                        suppressesTap: $suppressesTap,
                        onOpen: { slot, anchor in onChooserOpen?(slot, anchor, true) },
                        onDrag: { onChooserDrag?($0) },
                        onRelease: { onChooserRelease?() }
                    )
                )
                .onChange(of: suppressesTap) { _, suppressed in
                    // The press became a hold that opened the chooser.
                    if suppressed { isPressed = false }
                }
                .accessibilityElement()
                .accessibilityLabel(Text(button.accessibilityLabel ?? button.title))
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(configurableSlot == nil ? Text("") : Text(holdHint))
                .accessibilityAction {
                    handleTap()
                }
                .accessibilityActions {
                    if let slot = configurableSlot {
                        Button(changeActionName) { onChooserOpen?(slot, globalFrame, false) }
                    }
                }
        }
        .frame(height: buttonHeight)
    }

    /// The folded-down corner marking a key whose function can be changed.
    private var ear: CGFloat {
        configurableSlot == nil ? 0 : FunctionKeyEar.size(forKeyHeight: buttonHeight, isActionRow: false)
    }

    private var keyShape: FunctionKeyShape {
        FunctionKeyShape(cornerRadius: scaledCornerRadius, ear: ear)
    }

    /// The slot this key occupies, when reassignment is available here.
    private var configurableSlot: CalculatorFunctionSlot? {
        isConfigurable ? button.slot : nil
    }

    private var buttonSurface: some View {
        labelView
            .foregroundStyle(isHighlighted ? palette.accentText : button.foregroundColor(palette: palette))
            .frame(maxWidth: .infinity, minHeight: buttonHeight, maxHeight: buttonHeight)
            .background(buttonBackground)
            .functionKeyEar(cornerRadius: scaledCornerRadius, ear: ear, color: isHighlighted ? palette.accentText.opacity(0.3) : palette.functionKeyEar)
            .scaleEffect(reduceMotionEnabled ? 1.0 : pressPopScale)
            .overlay(
                keyShape
                    .fill(palette.buttonHoverOverlay)
                    .opacity(isPressed && !reduceMotionEnabled ? 1 : 0)
                    .allowsHitTesting(false)
            )
            .overlay {
                if isEqualsButton && shimmerVisible {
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
            .zIndex(pressPopScale > 1.001 ? 1 : 0)
            .animation(reduceMotionEnabled ? nil : .easeOut(duration: 0.08), value: isPressed)
    }

    private func pressGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                updatePressState(for: value, in: size)
            }
            .onEnded { value in
                finishPress(for: value, in: size)
            }
    }

    private func updatePressState(for value: DragGesture.Value, in size: CGSize) {
        if isHorizontalSwipeIntent(translation: value.translation) {
            touchCancelledBySwipe = true
        }

        let isInsideButton = contains(location: value.location, in: size)
        let isTapEligible = isTapEligible(translation: value.translation)
        let shouldBePressed = isInsideButton && isTapEligible && !touchCancelledBySwipe && !suppressesTap
        // Only the pressed highlight shows while the finger is down. The pop
        // waits for the tap to be accepted (`handleTap`): played on touch-down
        // it ran in full under every swipe that started on a key, even though
        // the swipe never entered the key (#122).
        isPressed = shouldBePressed
    }

    private func finishPress(for value: DragGesture.Value, in size: CGSize) {
        let shouldCommit = contains(location: value.location, in: size)
            && isTapEligible(translation: value.translation)
            && !touchCancelledBySwipe
            && !suppressesTap

        isPressed = false
        touchCancelledBySwipe = false

        if shouldCommit {
            handleTap()
        }
    }

    /// Follows the key's outline, so a press sliding into a dog-eared key's
    /// cut-away corner lets go like one sliding off the key (#131).
    private func contains(location: CGPoint, in size: CGSize) -> Bool {
        keyShape.path(in: CGRect(origin: .zero, size: size)).contains(location)
    }

    private func isTapEligible(translation: CGSize) -> Bool {
        hypot(translation.width, translation.height) <= CalculatorPagerGestureIntent.keyTapAllowance
    }

    /// A key gives up its press only once the pager would take the gesture.
    /// It used to give up after 8pt of sideways travel, which dropped digits
    /// when typing fast: a finger slides a little as it lifts toward the next
    /// key (#122).
    private func isHorizontalSwipeIntent(translation: CGSize) -> Bool {
        CalculatorPagerGestureIntent.isPagingIntent(translation: translation, axis: .horizontal)
    }

    private func handleTap() {
        // Bracketed for #90: the outer interval is the whole press handler, from
        // the tap being recognised to the last side effect returning. The
        // calculation alone is bracketed inside `action` (see `keypad`). The
        // gap between them is what confirmation and bookkeeping cost on the
        // main thread — precisely what the issue suspects.
        let state = InputLatencySignpost.beginPress()
        defer { InputLatencySignpost.endPress(state) }

        // The calculation runs first so the display updates as early as
        // possible; feedback is what the press *confirms*, not what it does, so
        // it must not sit in front of the result.
        action()
        pressFeedback(button.kind)
        triggerPressPopAnimation()
        guard !reduceMotionEnabled else {
            shimmerVisible = false
            return
        }
        guard isEqualsButton else { return }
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
        guard !reduceMotionEnabled else {
            pressPopScale = 1.0
            return
        }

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

    @ViewBuilder
    private var buttonBackground: some View {
        if isEqualsButton {
            keyShape
                .fill(palette.accentGradient)
        } else if let revealOrder = Self.operatorRevealOrder[button.title],
           let gradColor = palette.operatorColumnColor(for: button.title) {
            let overlayOpacity = min(1.0, max(0.0, operatorRevealProgress - Double(revealOrder))) * operatorAnimFadeOpacity
            ZStack {
                keyShape
                    .fill(button.backgroundStyle(palette: palette))
                keyShape
                    .fill(gradColor)
                    .opacity(overlayOpacity)
            }
        } else if isHighlighted {
            keyShape
                .fill(palette.accentGradient)
        } else {
            keyShape
                .fill(button.backgroundStyle(palette: palette))
        }
    }

    // A key whose assigned function is an SF Symbol draws the symbol; every
    // other key keeps the glyph rendering it has always had.
    @ViewBuilder
    private var labelView: some View {
        if let function = button.function, case .asset = function.presentation {
            FunctionKeyGlyph(
                function: function,
                currencySymbol: "",
                fontSize: symbolBaseSize,
                color: isHighlighted ? palette.accentText : button.foregroundColor(palette: palette)
            )
        } else if let symbolName = button.symbolName {
            // Sized like the text glyphs rather than like the vector assets,
            // which carry their own padding and so need the larger box.
            Image(systemName: symbolName)
                .font(EnterCalcFont.thinAppFont(size: symbolBaseSize))
        } else {
            glyphLabelView
        }
    }

    @ViewBuilder
    private var glyphLabelView: some View {
        switch button.title {
        case "1/x":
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
        case "x²":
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
        case "√x":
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
        default:
            Text(button.title)
                .font(buttonFont)
                .lineLimit(1)
                .minimumScaleFactor(isEnterWordButton ? 0.6 : 1)
        }
    }

    private var symbolBaseSize: CGFloat {
        let baseSize = min(metrics.buttonFontSize, buttonHeight * 0.52)
        let maxSize = max(baseSize, buttonHeight * 0.82)
        return min(max(baseSize, baseSize * controlDynamicTypeScale), maxSize)
    }

    private var boundedIconSquareSize: CGFloat {
        min(max(symbolBaseSize * 1.35, 24), buttonHeight * 0.9)
    }

    // The word on the Enter key scales with the text size like the other key
    // labels (#148), capped so it stays inside the key; longer translations
    // shrink to fit rather than wrap.
    private var enterKeyTextFontSize: CGFloat {
        let baseSize = max(10, metrics.memoryFontSize)
        let maxSize = max(baseSize, buttonHeight * 0.5)
        return min(max(baseSize, baseSize * controlDynamicTypeScale), maxSize)
    }

    private var isEnterWordButton: Bool {
        button.kind == .equals && button.title != "="
    }

    private var buttonFont: Font {
        // The Enter / = label is bold on iOS (#137); the Mac keeps it thin.
        if isEnterWordButton {
            return EnterCalcFont.appFont(size: enterKeyTextFontSize)
        }
        if button.kind == .equals {
            return EnterCalcFont.appFont(size: symbolBaseSize)
        }
        return EnterCalcFont.thinAppFont(size: symbolBaseSize)
    }
}

// Shared button style giving a subtle scale-down and color overlay while
// pressed, so every tappable control reacts consistently.
private struct IOSPressedButtonStyle: ButtonStyle {
    let cornerRadius: CGFloat
    let overlayColor: Color
    var overlayOpacity: Double = 1
    var pressedScale: CGFloat = 0.97

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(overlayColor)
                    .opacity(configuration.isPressed ? overlayOpacity : 0)
                    .allowsHitTesting(false)
            )
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// The display shimmer's tilt from device motion (#183).
@Observable
final class DisplayShimmerMotion {
    var offset: CGSize = .zero
    var angle: Double = -28
}

/// Moves and turns a shimmer layer with the device's tilt. The motion is read
/// here, in this modifier's own body, so a tilt redraws the shimmer alone.
struct DisplayShimmerTilt: ViewModifier {
    let motion: DisplayShimmerMotion
    var xScale: CGFloat = 1
    var yScale: CGFloat = 1
    var rotates = false
    /// Overrides the motion's angle, for the screen the intro sweep skips.
    var fixedAngle: Double?

    func body(content: Content) -> some View {
        let parallaxX = max(-8, min(8, motion.offset.width * 1.8))
        let parallaxY = max(-8, min(8, motion.offset.height * 1.8))
        content
            .rotationEffect(.degrees(rotates ? (fixedAngle ?? motion.angle) : 0))
            .offset(x: parallaxX * xScale, y: parallaxY * yScale)
    }
}
