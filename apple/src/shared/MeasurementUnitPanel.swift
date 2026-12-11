import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The UNIT pane for Measure mode (#139), opened from the UNIT button beside
/// the mode name the way VAT and TIP are in Currency mode.
///
/// It picks the unit results are shown in and, with the slider, how finely
/// they are written. With no unit picked, results follow the first unit
/// entered; tapping the picked unit again goes back to that. The far left of
/// the slider hides the ±. The trash puts every setting back to its default,
/// without asking. Every change re-renders the result on the display
/// straight away. Shared by iOS and macOS, like the Currency panes.
public struct MeasurementUnitPanel: View {
    private let settings: MeasurementDisplaySettings
    /// The unit the result is in right now, for Auto: the first unit entered.
    private let autoUnit: MeasurementOutputUnit
    private let numberStyle: NumberFormatStyle
    /// 2 for an area, 3 for a volume: the units read `m²` or `m³`,
    /// precision is in decimals and the Fractions switch fades out.
    private let power: Int
    /// The settings the trash goes back to.
    private var defaults: MeasurementDisplaySettings { .defaults(for: numberStyle) }
    private let palette: Palette
    private let localized: (String) -> String
    private let onChange: (MeasurementDisplaySettings) -> Void
    private let onDismiss: () -> Void

    @Environment(\.paneTextScale) private var textScale

    public init(
        settings: MeasurementDisplaySettings,
        autoUnit: MeasurementOutputUnit,
        power: Int = 1,
        numberStyle: NumberFormatStyle,
        palette: Palette,
        localized: @escaping (String) -> String,
        onChange: @escaping (MeasurementDisplaySettings) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.settings = settings
        self.autoUnit = autoUnit
        self.power = power
        self.numberStyle = numberStyle
        self.palette = palette
        self.localized = localized
        self.onChange = onChange
        self.onDismiss = onDismiss
    }

    private var unit: MeasurementOutputUnit { settings.outputUnit ?? autoUnit }

    private var stops: [MeasurementPrecision] { settings.precisionStops(for: unit, power: power) }

    /// The slider's position: each precision stop, coarse to fine.
    private var sliderIndex: Int {
        stops.firstIndex(of: settings.precision(for: unit, power: power)) ?? 0
    }

    private var exponent: String { power == 3 ? "³" : power == 2 ? "²" : "" }

    public var body: some View {
        CurrencyToolChrome(
            title: localized("measure.pane.title"),
            closeLabel: localized("currency.tool.close"),
            removeLabel: localized("measure.reset"),
            palette: palette,
            onRemove: { onChange(defaults) },
            onDismiss: onDismiss
        ) {
            VStack(spacing: 12) {
                unitGrid

                // Always laid out, so the pane keeps its height as the unit
                // changes; it fades in for inches and feet, which can be
                // written as fractions, and out for the rest.
                fractionsToggle
                    .modeControl(visible: unit.supportsFractions && power == 1)

                precisionSlider
            }
        }
    }

    private var fractionsBinding: Binding<Bool> {
        Binding(
            get: { settings.usesFractions },
            set: { isOn in update { $0.usesFractions = isOn } }
        )
    }

    private var fractionsLabel: some View {
        Text(localized("measure.fractions"))
            .paneFont(size: 13, weight: .medium)
            .foregroundStyle(palette.textPrimary)
    }

    /// A switch with the label at the leading edge and the switch at the
    /// trailing edge on both platforms; the Mac would otherwise draw a
    /// checkbox. On the Mac the visible text is hidden from VoiceOver, which
    /// reads it once as the switch's own label ("Fractions, on, switch"), and
    /// clicking it flips the switch as a checkbox's label would. The switch
    /// takes keyboard focus and Space like any Mac control.
    @ViewBuilder private var fractionsToggle: some View {
        #if os(macOS)
        HStack {
            fractionsLabel
                .accessibilityHidden(true)
                .contentShape(Rectangle())
                .onTapGesture { fractionsBinding.wrappedValue.toggle() }
            Spacer(minLength: 8)
            Toggle(isOn: fractionsBinding) { fractionsLabel }
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(palette.sliderTint)
        }
        #else
        Toggle(isOn: fractionsBinding) { fractionsLabel }
            .tint(palette.sliderTint)
        #endif
    }

    // MARK: Unit choice

    /// Metric and imperial rows of four. None picked means results follow
    /// the first unit entered; picking the chosen unit again unpicks it.
    private var unitGrid: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)
        return LazyVGrid(columns: columns, spacing: 6) {
            ForEach(MeasurementOutputUnit.allCases) { option in
                let isSelected = settings.outputUnit == option
                choiceButton(
                    title: option.baseUnit.displaySymbol(power: power) + exponent,
                    isSelected: isSelected,
                    accessibilityLabel: localized(option.nameKey)
                ) { update { $0.outputUnit = isSelected ? nil : option } }
            }
        }
    }

    // MARK: Precision

    private var precisionSlider: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(localized("measure.precision"))
                    .paneFont(size: 13, weight: .medium)
                    .foregroundStyle(palette.textSecondary)
                Spacer(minLength: 8)
                Text(precisionLabel(at: sliderIndex))
                    .paneFont(size: 13, weight: .medium)
                    .foregroundStyle(palette.textPrimary)
                    .monospacedDigit()
            }
            .accessibilityHidden(true)

            precisionStopSlider
            .tint(palette.sliderTint)
            .accessibilityLabel(Text(localized("measure.precision")))
            .accessibilityValue(Text(precisionLabel(at: sliderIndex, forSpeech: true)))
        }
    }

    private var precisionValue: Binding<Double> {
        Binding(
            get: { Double(sliderIndex) },
            set: { newValue in
                let index = Int(newValue.rounded())
                guard index != sliderIndex else { return }
                update { $0.setPrecision(stops[min(max(index, 0), stops.count - 1)], for: unit.baseUnit) }
            }
        )
    }

    /// The binding snaps to whole stops. On the Mac a `step` would draw a
    /// tick under every stop, which the iPhone slider and the Mac rounding
    /// slider do not show.
    @ViewBuilder private var precisionStopSlider: some View {
        #if os(macOS)
        Slider(value: precisionValue, in: 0...Double(stops.count - 1))
        #else
        Slider(value: precisionValue, in: 0...Double(stops.count - 1), step: 1)
        #endif
    }

    /// `0.01 in`, `1/16 in`, `1 mm`; `1/16″` where the language draws
    /// primes. VoiceOver gets the letters, which it reads as the unit.
    private func precisionLabel(at index: Int, forSpeech: Bool = false) -> String {
        let shownUnit = settings.toleranceUnit(for: unit, power: power)
        let shown = forSpeech ? shownUnit.symbol : shownUnit.displaySymbol(power: power)
        let symbol = shown + exponent
        let gap = LengthUnit.isPrime(shown) ? "" : " "
        switch stops[min(max(index, 0), stops.count - 1)] {
        case .decimals(let places):
            let formatter = MeasurementFormatter(settings: settings, numberStyle: numberStyle)
            let step = Decimal(sign: .plus, exponent: -places, significand: 1)
            return "\(formatter.decimalText(step, places: places))\(gap)\(symbol)"
        case .fraction(let denominator):
            return denominator == 1 ? "1\(gap)\(symbol)" : "1/\(denominator)\(gap)\(symbol)"
        }
    }

    // MARK: Helpers

    private func update(_ change: (inout MeasurementDisplaySettings) -> Void) {
        var updated = settings
        change(&updated)
        onChange(updated)
    }

    private func choiceButton(
        title: String,
        isSelected: Bool,
        accessibilityLabel: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .paneFont(size: 13, weight: .medium)
                .foregroundStyle(isSelected ? palette.accentText : palette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity, minHeight: PaneTextScale.grown(minimumButtonHeight, by: textScale))
                .contentShape(Rectangle())
        }
        .buttonStyle(KeyboardPlainButtonStyle())
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? AnyShapeStyle(palette.accentGradient) : AnyShapeStyle(palette.buttonFunction))
        )
        .accessibilityLabel(Text(accessibilityLabel ?? title))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var minimumButtonHeight: CGFloat {
        #if os(macOS)
        28
        #else
        36
        #endif
    }
}
