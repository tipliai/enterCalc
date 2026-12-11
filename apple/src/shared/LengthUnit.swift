import Foundation

/// A unit of length that Measure mode understands (#139).
///
/// Every length is held internally in millimetres as a `Decimal`, so the
/// inch↔millimetre conversion stays exact (1 in = 25.4 mm by definition) and
/// never drifts through a binary floating-point value.
public enum LengthUnit: String, CaseIterable, Identifiable, Sendable {
    case millimetre
    case centimetre
    case metre
    case kilometre
    case inch
    case foot
    case yard
    case mile

    public var id: String { rawValue }

    /// How many millimetres make one of this unit. All exact.
    public var millimetres: Decimal {
        switch self {
        case .millimetre: return 1
        case .centimetre: return 10
        case .metre: return 1_000
        case .kilometre: return 1_000_000
        case .inch: return Decimal(string: "25.4", locale: Locale(identifier: "en_US_POSIX"))!
        case .foot: return Decimal(string: "304.8", locale: Locale(identifier: "en_US_POSIX"))!
        case .yard: return Decimal(string: "914.4", locale: Locale(identifier: "en_US_POSIX"))!
        case .mile: return 1_609_344
        }
    }

    /// The short symbol shown after a value: `mm`, `in`, `ft`.
    ///
    /// The display always uses these rather than `'` and `"`, because the
    /// apostrophe is the Swiss grouping separator (`1'234`) and a value such as
    /// `1'234'` would be ambiguous. `'` and `"` are still accepted as input.
    public var symbol: String {
        switch self {
        case .millimetre: return "mm"
        case .centimetre: return "cm"
        case .metre: return "m"
        case .kilometre: return "km"
        case .inch: return "in"
        case .foot: return "ft"
        case .yard: return "yd"
        case .mile: return "mi"
        }
    }

    /// The symbol drawn on screen. Feet and inches follow the language:
    /// `ft` and `in` are English abbreviations, so other languages draw `′`
    /// and `″` (set by `measure.symbol.foot` and `measure.symbol.inch`).
    /// Only drawing changes: the calculation, copying and VoiceOver keep
    /// `symbol`. With a power (`ft²`) the letters stay, since `′²` reads badly.
    public func displaySymbol(power: Int = 1, localize: (String) -> String = localized) -> String {
        let key: String
        switch self {
        case .foot: key = "measure.symbol.foot"
        case .inch: key = "measure.symbol.inch"
        default: return symbol
        }
        guard power == 1 else { return symbol }
        let shown = localize(key)
        return shown.isEmpty || shown == key ? symbol : shown
    }

    /// The label on the unit's key. Metric keys show their symbol; the
    /// imperial ones use the language's own short form (`pulg`, `Zoll`,
    /// `インチ`), set by `measure.key.inch` and the like, so the row never
    /// mixes `mm` with `′`.
    public func keyLabel(localize: (String) -> String = localized) -> String {
        guard isImperial else { return symbol }
        let key = "measure.key.\(rawValue)"
        let label = localize(key)
        return label.isEmpty || label == key ? symbol : label
    }

    /// Whether a drawn symbol is a prime (`′`, `″`), which stands against
    /// its number at full size rather than as a small unit.
    public static func isPrime(_ shown: String) -> Bool {
        shown == "′" || shown == "″"
    }

    /// Pasted text with the app language's own unit words (`5 pies 3 pulg.`)
    /// written as the English symbols the parser reads (`5 ft 3 in`). The
    /// words come from `measure.paste.spellings`, a comma-separated list of
    /// `word=symbol` pairs that is empty in English, so they are only read
    /// in their own language. Only pasting uses it; typed letters do not.
    public static func englishSpellings(in text: String, localSpellings: String = localized("measure.paste.spellings")) -> String {
        var table: [String: String] = [:]
        for pair in localSpellings.split(separator: ",") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].isEmpty, parse(parts[1]) != nil else { continue }
            table[parts[0].lowercased()] = parts[1]
        }
        guard !table.isEmpty else { return text }

        var output = ""
        var word = ""
        var dropsDot = false
        func flush() {
            if let english = table[word.lowercased()] {
                output += english
                dropsDot = true
            } else {
                output += word
            }
            word = ""
        }
        for character in text {
            if character.isLetter {
                word.append(character)
                continue
            }
            let hadWord = !word.isEmpty
            flush()
            // The dot of an abbreviation (`pulg.`) goes with the word.
            if hadWord, dropsDot, character == "." {
                dropsDot = false
                continue
            }
            dropsDot = false
            output.append(character)
        }
        flush()
        return output
    }

    public var isImperial: Bool {
        switch self {
        case .inch, .foot, .yard, .mile: return true
        case .millimetre, .centimetre, .metre, .kilometre: return false
        }
    }

    /// Localization key for the unit's full name, used by VoiceOver and the
    /// unit chooser: "Inches".
    public var nameKey: String {
        "measure.unit.\(rawValue)"
    }

    /// The unit a value with no unit of its own takes when nothing else in the
    /// calculation names one: inches where the region measures in US customary
    /// units, millimetres elsewhere.
    public static func regionDefault(for locale: Locale = .current) -> LengthUnit {
        locale.measurementSystem == .us ? .inch : .millimetre
    }

    /// Every spelling accepted after a number, typed or pasted. Matched
    /// case-insensitively.
    static let spellings: [(String, LengthUnit)] = [
        ("millimetres", .millimetre), ("millimeters", .millimetre),
        ("millimetre", .millimetre), ("millimeter", .millimetre), ("mm", .millimetre),
        ("centimetres", .centimetre), ("centimeters", .centimetre),
        ("centimetre", .centimetre), ("centimeter", .centimetre), ("cm", .centimetre),
        ("kilometres", .kilometre), ("kilometers", .kilometre),
        ("kilometre", .kilometre), ("kilometer", .kilometre), ("km", .kilometre),
        ("metres", .metre), ("meters", .metre), ("metre", .metre), ("meter", .metre), ("m", .metre),
        ("inches", .inch), ("inch", .inch), ("in", .inch), ("\"", .inch), ("″", .inch), ("”", .inch),
        ("feet", .foot), ("foot", .foot), ("ft", .foot), ("'", .foot), ("′", .foot), ("’", .foot),
        ("yards", .yard), ("yard", .yard), ("yds", .yard), ("yd", .yard),
        ("miles", .mile), ("mile", .mile), ("mi", .mile)
    ]

    /// The unit spelled exactly by `text`, if any.
    public static func parse(_ text: String) -> LengthUnit? {
        let lowered = text.lowercased()
        return spellings.first { $0.0 == lowered }?.1
    }

    /// Whether `text` could still grow into a unit spelling: `k` on the way to
    /// `km`, `i` on the way to `in`. Lets typed letters wait for the rest.
    static func isPrefixOfSpelling(_ text: String) -> Bool {
        let lowered = text.lowercased()
        guard !lowered.isEmpty else { return false }
        return spellings.contains { $0.0.hasPrefix(lowered) }
    }
}

/// What a Measure-mode result is shown in. Feet with fractions on is
/// written as feet and inches (`2 ft 4 13/16 in`).
public enum MeasurementOutputUnit: Hashable, Identifiable, Sendable {
    case unit(LengthUnit)

    public static let allCases: [MeasurementOutputUnit] = LengthUnit.allCases.map { .unit($0) }

    public var id: String { baseUnit.rawValue }

    public init?(id: String) {
        guard let unit = LengthUnit(rawValue: id) else { return nil }
        self = .unit(unit)
    }

    public var baseUnit: LengthUnit {
        switch self {
        case .unit(let unit): return unit
        }
    }

    /// Whether the Fractions switch applies: inches (`28 13/16 in`) and feet
    /// (`2 ft 4 13/16 in`).
    public var supportsFractions: Bool {
        baseUnit == .inch || baseUnit == .foot
    }

    /// The short label on the unit chooser's buttons.
    public var symbol: String { baseUnit.symbol }

    public var nameKey: String { baseUnit.nameKey }
}
