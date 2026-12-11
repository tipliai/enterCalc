import Foundation

// Measure mode (#139): lengths in mixed units, added and subtracted with a ±
// tolerance carried through to the result.
//
// Everything here is pure value types, so it is tested without a view model.
// `MeasurementEntry` is the keypad's state machine; `MeasurementTerm` parses
// one written value (`5ft 3 1/2in`, `55mm ±0.2`); `MeasurementCalculation`
// evaluates a list of terms and operators; `MeasurementFormatter` writes a
// result in the chosen unit and precision.

private let posix = Locale(identifier: "en_US_POSIX")

private extension Decimal {
    static func power10(_ exponent: Int) -> Decimal {
        Decimal(sign: .plus, exponent: exponent, significand: 1)
    }

    var magnitude: Decimal { self < 0 ? -self : self }

    func rounded(_ scale: Int, _ mode: NSDecimalNumber.RoundingMode = .plain) -> Decimal {
        var value = self
        var result = Decimal()
        NSDecimalRound(&result, &value, scale, mode)
        return result
    }

    var doubleValue: Double { NSDecimalNumber(decimal: self).doubleValue }

    /// The square root, to nine decimal places, so whole roots stay whole
    /// (25,000,000 gives 5,000) rather than picking up binary noise.
    static func squareRoot(of value: Decimal) -> Decimal {
        let root = value.doubleValue.squareRoot()
        return (Decimal(string: String(format: "%.9f", root), locale: posix) ?? 0).rounded(9)
    }

    /// The real cube root, to nine decimal places (∛-8 is -2).
    static func cubeRoot(of value: Decimal) -> Decimal {
        let root = cbrt(value.doubleValue)
        return (Decimal(string: String(format: "%.9f", root), locale: posix) ?? 0).rounded(9)
    }
}

// MARK: - Measured values

/// A length with its tolerance, in millimetres; an area in square
/// millimetres when `power` is 2 (`8.8 m` squared, `8 ft × 10 ft`); a volume
/// in cubic millimetres when it is 3.
///
/// Both ways of combining tolerances are tracked at once, so the method can be
/// switched after the fact and the shown result updates without re-entering
/// anything.
public struct MeasuredLength: Equatable, Sendable {
    public var millimetres: Decimal
    /// Sum of the absolute tolerances: the worst case.
    public var worstCaseTolerance: Decimal
    /// Sum of the squared tolerances, for root-sum-square.
    public var toleranceSquares: Decimal
    /// 1 for a length, 2 for an area, 3 for a volume. `millimetres` and the
    /// tolerances are in millimetres to this power.
    public var power: Int = 1

    public var isArea: Bool { power == 2 }

    public init(millimetres: Decimal, tolerance: Decimal = 0, power: Int = 1) {
        self.millimetres = millimetres
        self.worstCaseTolerance = tolerance.magnitude
        self.toleranceSquares = tolerance * tolerance
        self.power = power
    }

    init(millimetres: Decimal, worstCaseTolerance: Decimal, toleranceSquares: Decimal, power: Int = 1) {
        self.millimetres = millimetres
        self.worstCaseTolerance = worstCaseTolerance
        self.toleranceSquares = toleranceSquares
        self.power = power
    }

    /// The product of two measured values: lengths multiply to an area. The
    /// tolerances combine to first order (|a|·Δb + |b|·Δa).
    func times(_ other: MeasuredLength) -> MeasuredLength {
        let a = millimetres, b = other.millimetres
        return MeasuredLength(
            millimetres: a * b,
            worstCaseTolerance: a.magnitude * other.worstCaseTolerance + b.magnitude * worstCaseTolerance,
            toleranceSquares: a * a * other.toleranceSquares + b * b * toleranceSquares,
            power: power + other.power
        )
    }

    /// This value divided by another: an area by a length gives a length.
    /// Nil when `other` is zero.
    func divided(by other: MeasuredLength) -> MeasuredLength? {
        let a = millimetres, b = other.millimetres
        guard b != 0 else { return nil }
        let quotient = a / b
        return MeasuredLength(
            millimetres: quotient,
            worstCaseTolerance: (worstCaseTolerance + quotient.magnitude * other.worstCaseTolerance) / b.magnitude,
            toleranceSquares: (toleranceSquares + quotient * quotient * other.toleranceSquares) / (b * b),
            power: power - other.power
        )
    }

    /// The side of a square of this area (`degree` 2) or of a cube of this
    /// volume (3). Nil when the power does not divide, or for the square root
    /// of a negative.
    func root(_ degree: Int) -> MeasuredLength? {
        guard power % degree == 0, degree == 3 || millimetres >= 0 else { return nil }
        let root = degree == 2 ? Decimal.squareRoot(of: millimetres) : Decimal.cubeRoot(of: millimetres)
        // d(x^(1/n)) = x^(1/n) / (n·x) dx
        let scale: Decimal = millimetres == 0 ? 0 : (root / (Decimal(degree) * millimetres)).magnitude
        return MeasuredLength(
            millimetres: root,
            worstCaseTolerance: worstCaseTolerance * scale,
            toleranceSquares: toleranceSquares * scale * scale,
            power: power / degree
        )
    }

    public func tolerance(_ method: MeasurementToleranceMethod) -> Decimal {
        switch method {
        case .worstCase:
            return worstCaseTolerance
        case .rootSumSquare:
            let root = toleranceSquares.doubleValue.squareRoot()
            return Decimal(string: String(format: "%.9f", root), locale: posix) ?? 0
        }
    }

    static func + (lhs: MeasuredLength, rhs: MeasuredLength) -> MeasuredLength {
        MeasuredLength(
            millimetres: lhs.millimetres + rhs.millimetres,
            worstCaseTolerance: lhs.worstCaseTolerance + rhs.worstCaseTolerance,
            toleranceSquares: lhs.toleranceSquares + rhs.toleranceSquares,
            power: lhs.power
        )
    }

    static func - (lhs: MeasuredLength, rhs: MeasuredLength) -> MeasuredLength {
        MeasuredLength(
            millimetres: lhs.millimetres - rhs.millimetres,
            worstCaseTolerance: lhs.worstCaseTolerance + rhs.worstCaseTolerance,
            toleranceSquares: lhs.toleranceSquares + rhs.toleranceSquares,
            power: lhs.power
        )
    }

    /// Scaling a length scales its tolerance by the same factor.
    func scaled(by factor: Decimal) -> MeasuredLength {
        MeasuredLength(
            millimetres: millimetres * factor,
            worstCaseTolerance: worstCaseTolerance * factor.magnitude,
            toleranceSquares: toleranceSquares * factor * factor,
            power: power
        )
    }

    public var negated: MeasuredLength {
        MeasuredLength(millimetres: -millimetres, worstCaseTolerance: worstCaseTolerance, toleranceSquares: toleranceSquares, power: power)
    }
}

public enum MeasurementToleranceMethod: String, CaseIterable, Sendable {
    /// Every error at its limit in the same direction.
    case worstCase
    /// Independent errors: the square root of the sum of squares.
    case rootSumSquare
}

public enum MeasurementError: Error, Equatable, Sendable {
    case invalidInput
    case divideByZero
    /// Units that do not go together: a length plus an area, anything past
    /// a volume, or a root that does not come out as a length or area.
    case mismatchedUnits
    /// Dividing by a length gives a ratio or an area's side; refused too.
    case divideByLength
    /// Money and lengths in one calculation: they are separate modes.
    case mixesCurrency
    case outOfRange

    /// The localization key for the message shown on the display.
    public var messageKey: String {
        switch self {
        case .invalidInput: return "error.invalidInput"
        case .divideByZero: return "error.divideByZero"
        case .mismatchedUnits: return "error.measure.units"
        case .divideByLength: return "error.measure.divideByLength"
        case .mixesCurrency: return "error.measure.currency"
        case .outOfRange: return "error.outOfRange"
        }
    }
}

// MARK: - Terms

/// One written value: a number with an optional unit, a mixed number
/// (`14 5/8`), a compound (`5ft 3 1/2in`), and optionally an explicit
/// tolerance (`55mm ±0.2`).
///
/// The canonical text is what the entry state keeps: `.` for the decimal
/// point, no grouping, unit symbols straight after their number (`55mm`),
/// and single spaces between the parts.
public struct MeasurementTerm: Equatable, Sendable {
    public struct Component: Equatable, Sendable {
        /// The number as written, in canonical form: `14`, `1.40`, `5/8`,
        /// `14 5/8`.
        public var text: String
        public var value: Decimal
        /// The smallest increment written: 1 for `14`, 0.01 for `1.40`,
        /// 1/8 for `14 5/8`.
        public var resolution: Decimal
        public var unit: LengthUnit?
    }

    public var isNegative: Bool
    public var components: [Component]
    public var explicitTolerance: Component?

    /// The unit a unitless part of a compound takes from the part before it:
    /// `5ft 3` is five feet three inches.
    static func nextSmaller(after unit: LengthUnit) -> LengthUnit? {
        switch unit {
        case .foot: return .inch
        case .yard: return .foot
        case .mile: return .yard
        case .metre: return .centimetre
        case .kilometre: return .metre
        case .centimetre: return .millimetre
        case .inch, .millimetre: return nil
        }
    }

    /// Parses canonical text. Returns nil for anything incomplete or
    /// malformed, so an entry is only committed once it means something.
    public static func parse(_ text: String) -> MeasurementTerm? {
        var body = text.trimmingCharacters(in: .whitespaces)
        var isNegative = false
        if body.hasPrefix("-") {
            isNegative = true
            body.removeFirst()
        }

        var parts = body.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty else { return nil }

        var tolerance: Component?
        if let index = parts.firstIndex(where: { $0.hasPrefix("±") }) {
            guard index == parts.count - 1 || index == parts.count - 2 else { return nil }
            var toleranceText = String(parts[index].dropFirst())
            if toleranceText.isEmpty, index + 1 < parts.count {
                toleranceText = parts[index + 1]
            } else if index + 1 < parts.count {
                return nil
            }
            guard let parsed = parseComponent(toleranceText, allowsMixed: false) else { return nil }
            tolerance = parsed
            parts.removeSubrange(index...)
        }

        var components: [Component] = []
        var index = 0
        while index < parts.count {
            let part = parts[index]
            // A whole number followed by a fraction is one mixed number.
            if index + 1 < parts.count,
               part.allSatisfy(\.isNumber),
               parts[index + 1].contains("/"),
               let mixed = parseComponent("\(part) \(parts[index + 1])", allowsMixed: true) {
                components.append(mixed)
                index += 2
                continue
            }
            guard let component = parseComponent(part, allowsMixed: false) else { return nil }
            components.append(component)
            index += 1
        }

        guard !components.isEmpty else { return nil }
        // Only the last part of a compound may lack a unit.
        if components.count > 1, components.dropLast().contains(where: { $0.unit == nil }) {
            return nil
        }
        for i in components.indices.dropFirst() where components[i].unit == nil {
            guard let previous = components[i - 1].unit,
                  let smaller = nextSmaller(after: previous) else { return nil }
            components[i].unit = smaller
        }
        // Each part of a compound is in a smaller unit than the one before:
        // `5ft 3in`, never `1ft 2ft`.
        for i in components.indices.dropFirst() {
            guard let previous = components[i - 1].unit, let unit = components[i].unit,
                  unit.millimetres < previous.millimetres else { return nil }
        }

        return MeasurementTerm(isNegative: isNegative, components: components, explicitTolerance: tolerance)
    }

    /// `14`, `1.4`, `5/8`, `14 5/8`, each with an optional unit suffix.
    private static func parseComponent(_ text: String, allowsMixed: Bool) -> Component? {
        var numberText = text
        var unitText = ""
        while let last = numberText.last, !(last.isNumber || last == "." || last == "/" || last == " ") {
            unitText.insert(last, at: unitText.startIndex)
            numberText.removeLast()
        }

        var unit: LengthUnit?
        if !unitText.isEmpty {
            guard let parsed = LengthUnit.parse(unitText) else { return nil }
            unit = parsed
        }

        guard let (value, resolution) = parseNumber(numberText, allowsMixed: allowsMixed) else { return nil }
        return Component(text: numberText, value: value, resolution: resolution, unit: unit)
    }

    static func parseNumber(_ text: String, allowsMixed: Bool) -> (Decimal, Decimal)? {
        if allowsMixed, text.contains(" ") {
            let pieces = text.split(separator: " ").map(String.init)
            guard pieces.count == 2,
                  pieces[0].allSatisfy(\.isNumber),
                  let whole = Decimal(string: pieces[0], locale: posix),
                  let (fraction, resolution) = parseFraction(pieces[1]) else { return nil }
            return (whole + fraction, resolution)
        }

        if text.contains("/") {
            return parseFraction(text)
        }

        guard !text.isEmpty,
              text.allSatisfy({ $0.isNumber || $0 == "." }),
              text.filter({ $0 == "." }).count <= 1,
              text.contains(where: \.isNumber),
              let value = Decimal(string: text, locale: posix) else { return nil }
        let decimals = text.split(separator: ".", omittingEmptySubsequences: false).dropFirst().first?.count ?? 0
        return (value, .power10(-decimals))
    }

    private static func parseFraction(_ text: String) -> (Decimal, Decimal)? {
        let pieces = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard pieces.count == 2,
              !pieces[0].isEmpty, !pieces[1].isEmpty,
              pieces[0].allSatisfy(\.isNumber), pieces[1].allSatisfy(\.isNumber),
              let numerator = Decimal(string: pieces[0], locale: posix),
              let denominator = Decimal(string: pieces[1], locale: posix),
              denominator != 0 else { return nil }
        return (numerator / denominator, 1 / denominator)
    }

    /// The first unit written in this term, if any.
    public var firstUnit: LengthUnit? {
        components.first?.unit
    }

    /// Whether the term names no unit at all: a plain number, which is a
    /// count beside × and ÷ and a length in the default unit beside + and −.
    public var isUnitless: Bool {
        components.count == 1 && components[0].unit == nil
    }

    /// A percentage typed in Measure mode, as canonical text: a plain number
    /// (no unit, no `±`) followed by `%`, such as `10%`. Nil for anything else.
    static func percentText(_ text: String) -> String? {
        guard text.hasSuffix("%"), let term = parse(String(text.dropLast())),
              term.isUnitless, term.explicitTolerance == nil else { return nil }
        return term.canonicalText + "%"
    }

    /// The fraction a percentage stands for: 0.1 for `10%`.
    static func percentValue(_ text: String) -> Decimal? {
        guard percentText(text) != nil, let term = parse(String(text.dropLast())) else { return nil }
        return term.scalarValue / 100
    }

    /// The plain number of a unitless term.
    var scalarValue: Decimal {
        let value = components.reduce(Decimal(0)) { $0 + $1.value }
        return isNegative ? -value : value
    }

    /// The term as a length, with unitless parts taking `defaultUnit`.
    /// A typed value is exact: its only tolerance is an explicit `±`.
    func length(defaultUnit: LengthUnit) -> MeasuredLength {
        var millimetres: Decimal = 0
        for component in components {
            millimetres += component.value * (component.unit ?? defaultUnit).millimetres
        }
        if isNegative { millimetres = -millimetres }

        let last = components[components.count - 1]
        let lastUnit = last.unit ?? defaultUnit
        let tolerance = explicitTolerance.map {
            $0.value * ($0.unit ?? lastUnit).millimetres
        } ?? 0
        return MeasuredLength(millimetres: millimetres, tolerance: tolerance)
    }

    /// Canonical text for this term.
    public var canonicalText: String {
        var pieces = components.map { $0.text + ($0.unit?.symbol ?? "") }
        if let explicitTolerance {
            pieces.append("±" + explicitTolerance.text + (explicitTolerance.unit?.symbol ?? ""))
        }
        return (isNegative ? "-" : "") + pieces.joined(separator: " ")
    }
}

// MARK: - Calculation

/// An item in a Measure-mode calculation.
public enum MeasurementItem: Equatable, Sendable {
    /// A typed value, as canonical text.
    case term(String)
    /// An earlier result carried into this calculation, with the unit it was
    /// first written in.
    case result(MeasuredLength, unit: LengthUnit?)
    case op(BinaryOperator)
    case open
    case close
    /// x², √x or 1/x on the value or group just before it.
    case function(MeasurementFunction)
}

/// The function keys Measure mode takes. Each applies to the value or group
/// before it, the way they apply to the value on screen in Basic.
public enum MeasurementFunction: String, Equatable, Sendable {
    /// A length squared is an area: `8.8 m` gives 77.44 m².
    case square
    /// The root of an area is a length.
    case squareRoot
    /// A length cubed is a volume: `2 m` gives 8 m³.
    case cube
    /// The cube root of a volume is a length.
    case cubeRoot
    /// 1/x, for plain numbers only.
    case reciprocal
}

/// The outcome of evaluating a calculation.
public struct MeasurementResult: Equatable, Sendable {
    public var length: MeasuredLength
    /// The first unit named in the calculation, the default result unit.
    public var firstUnit: LengthUnit?
}

public enum MeasurementCalculation {
    /// Values beyond this many millimetres (a million kilometres) are out of
    /// range.
    static let maximumMillimetres: Decimal = .power10(12)

    /// The largest value of a power: a million kilometres, or its square.
    static func maximum(_ power: Int) -> Decimal {
        .power10(12 * max(power, 1))
    }

    private enum Operand {
        case length(MeasuredLength)
        /// A plain number: a count by × and ÷, otherwise a length in the
        /// default unit.
        case scalar(Decimal, term: MeasurementTerm?)
        /// A percentage, as a fraction (0.1 for `10%`). After + or − it is a
        /// share of the value before it, as in Basic: `8 in + 10%` is 8.8 in.
        /// With × and ÷ it is the plain fraction.
        case percent(Decimal)

        /// This operand scaled by `factor`, keeping its kind.
        func scaled(by factor: Decimal) -> Operand {
            switch self {
            case .length(let length): return .length(length.scaled(by: factor))
            case .scalar(let value, _): return .scalar(value * factor, term: nil)
            case .percent(let value): return .percent(value * factor)
            }
        }

        /// A number with no unit and no `±`, which can be added to another
        /// such number and stay a count: `5 ft × (2 + 1)`.
        var plainNumber: Decimal? {
            guard case .scalar(let value, let term) = self, term?.explicitTolerance == nil else { return nil }
            return value
        }

        func asLength(defaultUnit: LengthUnit) -> MeasuredLength {
            switch self {
            case .length(let length): return length
            case .scalar(let value, let term):
                return term?.length(defaultUnit: defaultUnit) ?? MeasuredLength(millimetres: value * defaultUnit.millimetres)
            case .percent(let value):
                return MeasuredLength(millimetres: value * defaultUnit.millimetres)
            }
        }
    }

    /// The first unit written anywhere in `items`.
    public static func firstUnit(in items: [MeasurementItem]) -> LengthUnit? {
        for item in items {
            switch item {
            case .term(let text):
                if let unit = MeasurementTerm.parse(text)?.firstUnit { return unit }
            case .result(_, let unit):
                if let unit { return unit }
            case .op, .open, .close, .function:
                continue
            }
        }
        return nil
    }

    /// Evaluates `items` with the usual precedence. Values with no unit take
    /// the first unit in the calculation, or `fallbackUnit` if none is named.
    public static func evaluate(
        _ items: [MeasurementItem],
        fallbackUnit: LengthUnit
    ) -> Result<MeasurementResult, MeasurementError> {
        let firstUnit = firstUnit(in: items)
        let defaultUnit = firstUnit ?? fallbackUnit
        var values: [Operand] = []
        var operators: [MeasurementItem] = []

        func precedence(_ op: BinaryOperator) -> Int {
            switch op {
            case .multiply, .divide: return 2
            case .add, .subtract: return 1
            }
        }

        func applyTop() -> MeasurementError? {
            guard case .op(let op)? = operators.popLast(),
                  let rhs = values.popLast(),
                  let lhs = values.popLast() else { return .invalidInput }

            let result: Operand
            switch (op, lhs, rhs) {
            case (.add, _, .percent(let share)):
                result = lhs.scaled(by: 1 + share)
            case (.subtract, _, .percent(let share)):
                result = lhs.scaled(by: 1 - share)
            case (.multiply, _, .percent(let factor)):
                result = lhs.scaled(by: factor)
            case (.multiply, .percent(let factor), _):
                result = rhs.scaled(by: factor)
            case (.divide, _, .percent(let divisor)):
                guard divisor != 0 else { return .divideByZero }
                result = lhs.scaled(by: 1 / divisor)
            case (.divide, .percent(let value), .scalar(let divisor, _)):
                guard divisor != 0 else { return .divideByZero }
                result = .percent(value / divisor)
            case (.add, _, _) where lhs.plainNumber != nil && rhs.plainNumber != nil:
                result = .scalar(lhs.plainNumber! + rhs.plainNumber!, term: nil)
            case (.subtract, _, _) where lhs.plainNumber != nil && rhs.plainNumber != nil:
                result = .scalar(lhs.plainNumber! - rhs.plainNumber!, term: nil)
            case (.add, _, _), (.subtract, _, _):
                let a = lhs.asLength(defaultUnit: defaultUnit)
                let b = rhs.asLength(defaultUnit: defaultUnit)
                // A length and an area cannot be added.
                guard a.power == b.power else { return .mismatchedUnits }
                result = .length(op == .add ? a + b : a - b)
            case (.multiply, .length(let a), .length(let b)):
                let product = a.times(b)
                guard product.power <= 3 else { return .mismatchedUnits }
                result = .length(product)
            case (.divide, .length(let a), .length(let b)) where a.power > b.power:
                guard let quotient = a.divided(by: b) else { return .divideByZero }
                result = .length(quotient)
            case (.multiply, .length(let length), .scalar(let factor, _)),
                 (.multiply, .scalar(let factor, _), .length(let length)):
                result = .length(length.scaled(by: factor))
            case (.multiply, .scalar(let a, _), .scalar(let b, _)):
                result = .scalar(a * b, term: nil)
            case (.divide, _, .length):
                return .divideByLength
            case (.divide, .length(let length), .scalar(let divisor, _)):
                guard divisor != 0 else { return .divideByZero }
                result = .length(length.scaled(by: 1 / divisor))
            case (.divide, .scalar(let a, _), .scalar(let b, _)):
                guard b != 0 else { return .divideByZero }
                result = .scalar(a / b, term: nil)
            }

            if case .length(let length) = result, length.millimetres.magnitude > maximum(length.power) {
                return .outOfRange
            }
            values.append(result)
            return nil
        }

        /// Applies a function key to the value before it.
        func apply(_ function: MeasurementFunction) -> MeasurementError? {
            guard let value = values.popLast() else { return .invalidInput }
            let result: Operand
            switch (function, value) {
            case (.square, .length(let length)), (.cube, .length(let length)):
                var product = length.times(length)
                if function == .cube { product = product.times(length) }
                guard product.power <= 3 else { return .mismatchedUnits }
                result = .length(product)
            case (.square, .scalar(let number, _)):
                result = .scalar(number * number, term: nil)
            case (.cube, .scalar(let number, _)):
                result = .scalar(number * number * number, term: nil)
            case (.square, .percent(let share)):
                result = .percent(share * share)
            case (.cube, .percent(let share)):
                result = .percent(share * share * share)
            case (.squareRoot, .length(let length)), (.cubeRoot, .length(let length)):
                let degree = function == .squareRoot ? 2 : 3
                guard length.power % degree == 0 else { return .mismatchedUnits }
                guard let side = length.root(degree) else { return .invalidInput }
                result = .length(side)
            case (.squareRoot, .scalar(let number, _)):
                guard number >= 0 else { return .invalidInput }
                result = .scalar(Decimal.squareRoot(of: number), term: nil)
            case (.cubeRoot, .scalar(let number, _)):
                result = .scalar(Decimal.cubeRoot(of: number), term: nil)
            case (.squareRoot, .percent(let share)):
                guard share >= 0 else { return .invalidInput }
                result = .percent(Decimal.squareRoot(of: share))
            case (.cubeRoot, .percent(let share)):
                result = .percent(Decimal.cubeRoot(of: share))
            case (.reciprocal, .length):
                return .divideByLength
            case (.reciprocal, .scalar(let number, _)):
                guard number != 0 else { return .divideByZero }
                result = .scalar(1 / number, term: nil)
            case (.reciprocal, .percent(let share)):
                guard share != 0 else { return .divideByZero }
                result = .scalar(1 / share, term: nil)
            }
            if case .length(let length) = result, length.millimetres.magnitude > maximum(length.power) {
                return .outOfRange
            }
            values.append(result)
            return nil
        }

        var expectsValue = true
        for item in items {
            switch item {
            case .term(let text) where text.hasSuffix("%"):
                guard expectsValue, let share = MeasurementTerm.percentValue(text) else { return .failure(.invalidInput) }
                values.append(.percent(share))
                expectsValue = false
            case .term(let text):
                guard expectsValue, let term = MeasurementTerm.parse(text) else { return .failure(.invalidInput) }
                values.append(term.isUnitless
                    ? .scalar(term.scalarValue, term: term)
                    : .length(term.length(defaultUnit: defaultUnit)))
                expectsValue = false
            case .result(let length, _):
                guard expectsValue else { return .failure(.invalidInput) }
                values.append(.length(length))
                expectsValue = false
            case .open:
                guard expectsValue else { return .failure(.invalidInput) }
                operators.append(.open)
            case .close:
                guard !expectsValue else { return .failure(.invalidInput) }
                while let top = operators.last, top != .open {
                    if let error = applyTop() { return .failure(error) }
                }
                guard operators.popLast() == .open else { return .failure(.invalidInput) }
            case .function(let function):
                guard !expectsValue else { return .failure(.invalidInput) }
                if let error = apply(function) { return .failure(error) }
            case .op(let op):
                guard !expectsValue else { return .failure(.invalidInput) }
                while case .op(let top)? = operators.last, precedence(top) >= precedence(op) {
                    if let error = applyTop() { return .failure(error) }
                }
                operators.append(.op(op))
                expectsValue = true
            }
        }

        guard !expectsValue else { return .failure(.invalidInput) }
        while let top = operators.last {
            guard top != .open else { return .failure(.invalidInput) }
            if let error = applyTop() { return .failure(error) }
        }
        guard values.count == 1, let value = values.first else { return .failure(.invalidInput) }

        let length = value.asLength(defaultUnit: defaultUnit)
        guard length.millimetres.magnitude <= maximum(length.power) else { return .failure(.outOfRange) }
        return .success(MeasurementResult(length: length, firstUnit: firstUnit))
    }
}

// MARK: - Display settings and formatting

/// How fine a Measure-mode result is written.
public enum MeasurementPrecision: Hashable, Sendable {
    case decimals(Int)
    /// To the nearest 1/denominator of an inch.
    case fraction(Int)

    public static let decimalStops: [MeasurementPrecision] = (0...4).map { .decimals($0) }
    public static let fractionStops: [MeasurementPrecision] = [1, 2, 4, 8, 16, 32, 64].map { .fraction($0) }
}

/// A page's Measure-mode display choices, set in the UNIT pane.
public struct MeasurementDisplaySettings: Equatable, Sendable {
    /// The unit results are shown in. Nil follows the first unit entered.
    public var outputUnit: MeasurementOutputUnit?
    /// Decimal places the user chose for a unit. A unit not listed uses its
    /// own default (`defaultDecimalPlaces(for:)`), so centimetres and miles
    /// can each have the precision that suits them.
    public var decimalPlacesByUnit: [LengthUnit: Int]
    /// The fraction step the user chose for inches or feet, as a
    /// denominator (16 is 1/16 in). Unlisted, it is 1/16.
    public var fractionDenominatorByUnit: [LengthUnit: Int]
    /// The user's Fractions switch, or nil while they have not touched it.
    public var fractionsPreference: Bool?
    /// Fractions when the user has not chosen: on for the US number format
    /// (1,234.56), off for every other (#139).
    public var defaultUsesFractions: Bool
    /// How a typed ± combines across terms.
    public var toleranceMethod: MeasurementToleranceMethod

    /// Whether inch and feet results are written with fractions.
    public var usesFractions: Bool {
        get { fractionsPreference ?? defaultUsesFractions }
        set { fractionsPreference = newValue }
    }

    public static let `default` = MeasurementDisplaySettings()

    public init(
        outputUnit: MeasurementOutputUnit? = nil,
        decimalPlacesByUnit: [LengthUnit: Int] = [:],
        fractionDenominatorByUnit: [LengthUnit: Int] = [:],
        fractionsPreference: Bool? = nil,
        defaultUsesFractions: Bool = false,
        toleranceMethod: MeasurementToleranceMethod = .worstCase
    ) {
        self.outputUnit = outputUnit
        self.decimalPlacesByUnit = decimalPlacesByUnit.mapValues(Self.clampedDecimalPlaces)
        self.fractionDenominatorByUnit = fractionDenominatorByUnit.filter { Self.isFractionStop($0.value) }
        self.fractionsPreference = fractionsPreference
        self.defaultUsesFractions = defaultUsesFractions
        self.toleranceMethod = toleranceMethod
    }

    /// The default for a page in `style`: fractions on for the US format.
    public static func defaults(for style: NumberFormatStyle) -> MeasurementDisplaySettings {
        MeasurementDisplaySettings(defaultUsesFractions: style == .western)
    }

    /// Decimal places a unit starts with: hundredths for every unit.
    public static func defaultDecimalPlaces(for unit: LengthUnit) -> Int { 2 }

    /// The fraction step a unit starts with: 1/16 for inches, and 1/4 in
    /// for feet, written as feet and inches.
    public static func defaultFractionDenominator(for unit: LengthUnit) -> Int {
        unit == .foot ? 4 : 16
    }

    public func decimalPlaces(for unit: LengthUnit) -> Int {
        decimalPlacesByUnit[unit] ?? Self.defaultDecimalPlaces(for: unit)
    }

    public func fractionDenominator(for unit: LengthUnit) -> Int {
        fractionDenominatorByUnit[unit] ?? Self.defaultFractionDenominator(for: unit)
    }

    private static func clampedDecimalPlaces(_ places: Int) -> Int { min(max(places, 0), 4) }

    private static func isFractionStop(_ denominator: Int) -> Bool {
        MeasurementPrecision.fractionStops.contains(.fraction(denominator))
    }

    /// What a page stores: the result unit, each precision the user changed
    /// and the Fractions switch once set, as `unit=in;dp.cm=2;fd.in=32;fr=1`.
    /// Defaults are not stored, so they can improve later; nor is the
    /// number-format default, so it follows the format.
    public var serialized: String {
        var parts: [String] = []
        if let outputUnit { parts.append("unit=\(outputUnit.id)") }
        for unit in LengthUnit.allCases {
            if let places = decimalPlacesByUnit[unit] { parts.append("dp.\(unit.rawValue)=\(places)") }
        }
        for unit in LengthUnit.allCases {
            if let denominator = fractionDenominatorByUnit[unit] { parts.append("fd.\(unit.rawValue)=\(denominator)") }
        }
        if let fractionsPreference { parts.append("fr=\(fractionsPreference ? 1 : 0)") }
        return parts.joined(separator: ";")
    }

    /// Reads `serialized`; anything missing or unreadable keeps its default.
    public init(serialized: String?, numberStyle: NumberFormatStyle) {
        self = .defaults(for: numberStyle)
        guard let serialized, !serialized.isEmpty else { return }
        for part in serialized.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { continue }
            let key = pair[0]
            if key == "unit" {
                outputUnit = MeasurementOutputUnit(id: pair[1])
            } else if key == "fr" {
                fractionsPreference = pair[1] == "1"
            } else if key.hasPrefix("dp."), let unit = LengthUnit(rawValue: String(key.dropFirst(3))), let value = Int(pair[1]) {
                decimalPlacesByUnit[unit] = Self.clampedDecimalPlaces(value)
            } else if key.hasPrefix("fd."), let unit = LengthUnit(rawValue: String(key.dropFirst(3))),
                      let value = Int(pair[1]), Self.isFractionStop(value) {
                fractionDenominatorByUnit[unit] = value
            }
        }
    }

    /// The unit a result is shown in: the chosen one, or else the first unit
    /// entered, or else `fallback`.
    public func effectiveOutputUnit(firstUnit: LengthUnit?, fallback: LengthUnit) -> MeasurementOutputUnit {
        outputUnit ?? .unit(firstUnit ?? fallback)
    }

    /// Lengths in inches and feet can be written as fractions; areas cannot.
    public func writesFractions(in unit: MeasurementOutputUnit, power: Int = 1) -> Bool {
        power == 1 && unit.supportsFractions && usesFractions
    }

    /// The unit the precision and ± are written in: inches for feet written
    /// as feet and inches, otherwise the result unit.
    public func toleranceUnit(for unit: MeasurementOutputUnit, power: Int = 1) -> LengthUnit {
        unit.baseUnit == .foot && writesFractions(in: unit, power: power) ? .inch : unit.baseUnit
    }

    public func precision(for unit: MeasurementOutputUnit, power: Int = 1) -> MeasurementPrecision {
        writesFractions(in: unit, power: power)
            ? .fraction(fractionDenominator(for: unit.baseUnit))
            : .decimals(decimalPlaces(for: unit.baseUnit))
    }

    /// The slider's stops for `unit`, coarse to fine. The slider adds an Off
    /// stop at the far left, which hides the ±.
    public func precisionStops(for unit: MeasurementOutputUnit, power: Int = 1) -> [MeasurementPrecision] {
        writesFractions(in: unit, power: power) ? MeasurementPrecision.fractionStops : MeasurementPrecision.decimalStops
    }

    /// Sets the precision for one unit; other units keep theirs.
    public mutating func setPrecision(_ precision: MeasurementPrecision, for unit: LengthUnit) {
        switch precision {
        case .decimals(let places): decimalPlacesByUnit[unit] = Self.clampedDecimalPlaces(places)
        case .fraction(let denominator):
            if Self.isFractionStop(denominator) { fractionDenominatorByUnit[unit] = denominator }
        }
    }
}

/// Writes lengths and results for the display, copy and history.
public struct MeasurementFormatter {
    public var settings: MeasurementDisplaySettings
    public var numberStyle: NumberFormatStyle
    /// The rounding control's level, applied after the UNIT pane's precision
    /// (#139). As in Basic, each level drops one more digit, so a higher
    /// level is coarser: from 2 decimals, level 1 keeps 1 and level 2 whole
    /// units. A fraction halves its step per level, 1/16 to 1/8, 1/4, 1/2
    /// and whole inches. Past whole units it stays at whole units.
    public var roundingLevel: Int?

    public init(settings: MeasurementDisplaySettings, numberStyle: NumberFormatStyle, roundingLevel: Int? = nil) {
        self.settings = settings
        self.numberStyle = numberStyle
        self.roundingLevel = roundingLevel
    }

    /// The UNIT pane's precision for `unit`, made coarser by any rounding.
    /// Areas are always decimal.
    public func precision(for unit: MeasurementOutputUnit, power: Int = 1) -> MeasurementPrecision {
        let precision = settings.precision(for: unit, power: power)
        guard let level = roundingLevel.map({ max($0, 0) }) else { return precision }
        switch precision {
        case .decimals(let decimals):
            return .decimals(max(decimals - level, 0))
        case .fraction(var denominator):
            for _ in 0..<level where denominator > 1 { denominator /= 2 }
            return .fraction(denominator)
        }
    }

    /// `28.79 in`, `2 ft 4 13/16 in`, `731.28 mm`, at the chosen precision.
    public func resultText(_ length: MeasuredLength, unit: MeasurementOutputUnit) -> String {
        valueText(length.millimetres, unit: unit, power: length.power).0
    }

    /// Whether the shown result is only about right: the precision rounded it,
    /// or an input carried a tolerance. The operation line then ends in `≈`.
    public func isApproximate(_ length: MeasuredLength, unit: MeasurementOutputUnit) -> Bool {
        valueText(length.millimetres, unit: unit, power: length.power).1 != 0 || length.worstCaseTolerance != 0
    }

    /// The value in `unit` at the chosen precision, and how far rounding moved
    /// it, in millimetres.
    public func valueText(_ millimetres: Decimal, unit: MeasurementOutputUnit, power: Int = 1) -> (String, Decimal) {
        let isNegative = millimetres < 0
        let sign = isNegative ? "-" : ""
        let magnitude = millimetres.magnitude

        // An area, in the square of the chosen unit: `77.44 m²`, `0.03 mi²`.
        if power != 1 {
            var places = 2
            if case .decimals(let decimals) = precision(for: unit, power: power) { places = decimals }
            var size: Decimal = 1
            for _ in 0..<power { size *= unit.baseUnit.millimetres }
            let exact = magnitude / size
            let rounded = exact.rounded(places)
            let error = ((rounded - exact) * size).magnitude
            let signText = isNegative && rounded != 0 ? "-" : ""
            let exponent = power == 2 ? "²" : "³"
            return ("\(signText)\(decimalText(rounded, places: places))\(unit.baseUnit.symbol)\(exponent)", error)
        }

        switch (unit, precision(for: unit)) {
        case (.unit(.foot), .fraction(let denominator)):
            let steps = (magnitude / LengthUnit.inch.millimetres * Decimal(denominator)).rounded(0)
            let error = (steps / Decimal(denominator) * LengthUnit.inch.millimetres - magnitude).magnitude
            let stepsPerFoot = Decimal(12 * denominator)
            let feet = (steps / stepsPerFoot).rounded(0, .down)
            let inchSteps = steps - feet * stepsPerFoot
            let inches = fractionText(steps: inchSteps, denominator: denominator)
            let shownSign = steps == 0 ? "" : sign
            let text: String
            if feet == 0 {
                text = "\(inches)in"
            } else if inchSteps == 0 {
                text = "\(groupedInteger(feet))ft"
            } else {
                text = "\(groupedInteger(feet))ft \(inches)in"
            }
            return (shownSign + text, error)
        case (.unit(let lengthUnit), .fraction(let denominator)):
            let steps = (magnitude / lengthUnit.millimetres * Decimal(denominator)).rounded(0)
            let error = (steps / Decimal(denominator) * lengthUnit.millimetres - magnitude).magnitude
            let shownSign = steps == 0 ? "" : sign
            return ("\(shownSign)\(fractionText(steps: steps, denominator: denominator))\(lengthUnit.symbol)", error)
        case (.unit(let lengthUnit), .decimals(let places)):
            let exact = magnitude / lengthUnit.millimetres
            let rounded = exact.rounded(places)
            let error = ((rounded - exact) * lengthUnit.millimetres).magnitude
            let signText = isNegative && rounded != 0 ? "-" : ""
            return ("\(signText)\(decimalText(rounded, places: places))\(lengthUnit.symbol)", error)
        }
    }

    /// `13/16`, `28 13/16`, `28`, from a count of 1/denominator steps.
    private func fractionText(steps: Decimal, denominator: Int) -> String {
        let whole = (steps / Decimal(denominator)).rounded(0, .down)
        var numerator = Int(truncating: (steps - whole * Decimal(denominator)) as NSDecimalNumber)
        var reduced = denominator
        while numerator > 0, numerator % 2 == 0, reduced % 2 == 0 {
            numerator /= 2
            reduced /= 2
        }
        if numerator == 0 { return groupedInteger(whole) }
        if whole == 0 { return "\(numerator)/\(reduced)" }
        return "\(groupedInteger(whole)) \(numerator)/\(reduced)"
    }

    /// A non-negative value with exactly `places` decimals, in the page's
    /// number format.
    func decimalText(_ value: Decimal, places: Int) -> String {
        let plain = NSDecimalNumber(decimal: value.rounded(places)).stringValue
        let pieces = plain.split(separator: ".", omittingEmptySubsequences: false)
        let integer = String(pieces[0])
        var fraction = pieces.count > 1 ? String(pieces[1]) : ""
        while fraction.count < places { fraction.append("0") }
        let grouped = groupDigits(integer)
        return places > 0 ? grouped + numberStyle.decimalSeparator + fraction : grouped
    }

    private func groupedInteger(_ value: Decimal) -> String {
        groupDigits(NSDecimalNumber(decimal: value).stringValue)
    }

    func groupDigits(_ digits: String) -> String {
        guard digits.count > 3, digits.allSatisfy(\.isNumber) else { return digits }
        let separator = numberStyle.groupingSeparator
        var groups: [String] = []
        var remaining = Substring(digits)
        groups.insert(String(remaining.suffix(3)), at: 0)
        remaining = remaining.dropLast(3)
        let size = numberStyle.usesIndianGrouping ? 2 : 3
        while !remaining.isEmpty {
            groups.insert(String(remaining.suffix(size)), at: 0)
            remaining = remaining.dropLast(size)
        }
        return groups.joined(separator: separator)
    }

    /// A term's canonical text as the display shows it: `14 5/8 in`,
    /// `1,4 in` with a comma decimal, `55 mm ±0,2`.
    public func termText(_ canonical: String) -> String {
        var output = ""
        var index = canonical.startIndex
        while index < canonical.endIndex {
            let character = canonical[index]
            if character.isNumber {
                var end = index
                while end < canonical.endIndex, canonical[end].isNumber { end = canonical.index(after: end) }
                let run = String(canonical[index..<end])
                let previous = index > canonical.startIndex ? canonical[canonical.index(before: index)] : nil
                output += (previous == "." || previous == "/") ? run : groupDigits(run)
                index = end
            } else if character.isLetter || character == "'" || character == "\"" {
                var end = index
                while end < canonical.endIndex, canonical[end].isLetter || canonical[end] == "'" || canonical[end] == "\"" {
                    end = canonical.index(after: end)
                }
                let letters = String(canonical[index..<end])
                output += LengthUnit.parse(letters)?.symbol ?? letters
                index = end
            } else if character == "." {
                output += numberStyle.decimalSeparator
                index = canonical.index(after: index)
            } else {
                output.append(character)
                index = canonical.index(after: index)
            }
        }
        return output
    }

    /// The operation line for `items`. With `defaultUnit`, a value written
    /// without a unit shows the one it was taken in (`14 5/8 in`), so the
    /// assumption is visible, except beside × and ÷, where it is a count.
    public func itemsText(_ items: [MeasurementItem], resultUnit: MeasurementOutputUnit, defaultUnit: LengthUnit? = nil) -> String {
        func isScaling(_ item: MeasurementItem?) -> Bool {
            item == .op(.multiply) || item == .op(.divide)
        }
        func isPlainNumber(_ item: MeasurementItem) -> Bool {
            switch item {
            case .term(let text):
                guard let term = MeasurementTerm.parse(text) else { return false }
                return term.isUnitless && term.explicitTolerance == nil
            case .result: return false
            case .op, .open, .close, .function: return true
            }
        }
        /// Whether the plain number at `index` is a count: next to × or ÷,
        /// or in a group of plain numbers that is, as in `5 ft × (2 + 1)`.
        func isCount(_ index: Int) -> Bool {
            var low = index, high = index
            // A function key on a plain number keeps it a number: `8²`.
            if case .function? = index + 1 < items.count ? items[index + 1] : nil { return true }
            while true {
                if isScaling(low > 0 ? items[low - 1] : nil)
                    || isScaling(high + 1 < items.count ? items[high + 1] : nil) {
                    return true
                }
                var depth = 0
                var open: Int?
                for i in stride(from: low - 1, through: 0, by: -1) {
                    if items[i] == .close { depth += 1 }
                    if items[i] == .open {
                        if depth == 0 { open = i; break }
                        depth -= 1
                    }
                }
                guard let open else { return false }
                depth = 0
                var close = items.count - 1
                for i in (open + 1)..<items.count {
                    if items[i] == .open { depth += 1 }
                    if items[i] == .close {
                        if depth == 0 { close = i; break }
                        depth -= 1
                    }
                }
                // A group still being typed runs to the end.
                let end = items[close] == .close ? close : items.count
                guard items[(open + 1)..<end].allSatisfy(isPlainNumber) else { return false }
                low = open
                high = close
            }
        }
        // No space inside parentheses: `( 1 in + 2 in )` reads oddly.
        func joined(_ pieces: some Sequence<String>) -> String {
            pieces.joined(separator: " ")
                .replacingOccurrences(of: "( ", with: "(")
                .replacingOccurrences(of: " )", with: ")")
        }
        var pieces: [String] = []
        // Where the last value or group starts, for a function key after it.
        var operandStart: Int?
        var openStarts: [Int] = []
        for (index, item) in items.enumerated() {
            switch item {
            case .term(let text):
                var shown = termText(text)
                if let defaultUnit, MeasurementTerm.parse(text)?.isUnitless == true, !isCount(index) {
                    shown += defaultUnit.symbol
                }
                operandStart = pieces.count
                pieces.append(shown)
            case .result(let length, _):
                operandStart = pieces.count
                pieces.append(valueText(length.millimetres, unit: resultUnit, power: length.power).0)
            case .op(let op):
                pieces.append(op.symbol)
                operandStart = nil
            case .open:
                openStarts.append(pieces.count)
                pieces.append("(")
            case .close:
                pieces.append(")")
                operandStart = openStarts.popLast()
            case .function(let function):
                guard let start = operandStart else { continue }
                let operand = joined(pieces[start...])
                // A group already has its brackets; a number with a unit
                // needs them, so `(8.8m)²` is not read as 8.8 m².
                let isGroup = index > 0 && items[index - 1] == .close
                let bare = isGroup || !operand.contains(where: { $0 == " " || $0.isLetter || $0 == "'" || $0 == "\"" })
                pieces.removeSubrange(start...)
                switch function {
                case .square: pieces.append(bare ? operand + "²" : "(\(operand))²")
                case .cube: pieces.append(bare ? operand + "³" : "(\(operand))³")
                case .squareRoot: pieces.append(isGroup ? "√" + operand : "√(\(operand))")
                case .cubeRoot: pieces.append(isGroup ? "∛" + operand : "∛(\(operand))")
                case .reciprocal: pieces.append(isGroup ? "1/" + operand : "1/(\(operand))")
                }
            }
        }
        return joined(pieces)
    }
}

// MARK: - Entry state

/// The keypad's state in Measure mode: what has been entered so far, the
/// value being typed, and the last result.
public struct MeasurementEntry: Equatable, Sendable {
    /// Committed values, operators and parentheses.
    public private(set) var items: [MeasurementItem] = []
    /// The value being typed, as canonical text. Empty when none.
    public private(set) var current: String = ""
    /// The last result, shown until the next entry starts.
    public private(set) var result: MeasurementResult?
    /// The calculation `result` came from, for the operation line.
    public private(set) var evaluatedItems: [MeasurementItem]?
    /// The error on the display, as a localization key.
    public private(set) var errorKey: String?
    /// The unit letters as typed, which the display may show filled in: `i`
    /// shows as `in`.
    private var typedUnitLetters = ""

    static let maxDigits = 15

    public init() {}

    /// Equal when everything shown is: the typed unit letters only decide
    /// how the next letter fills in, so they are left out, and a letter that
    /// changes nothing on screen is not an undo step.
    public static func == (lhs: MeasurementEntry, rhs: MeasurementEntry) -> Bool {
        lhs.items == rhs.items
            && lhs.current == rhs.current
            && lhs.result == rhs.result
            && lhs.evaluatedItems == rhs.evaluatedItems
            && lhs.errorKey == rhs.errorKey
    }

    public var hasPendingCalculation: Bool { !items.isEmpty }

    /// Whether the display shows a finished result with nothing typed since.
    public var isShowingResult: Bool {
        result != nil && items.isEmpty && current.isEmpty
    }

    /// Something is entered towards a calculation: an operator or bracket,
    /// or a value with a unit. A bare number or a finished result is not.
    public var isMidCalculation: Bool {
        !items.isEmpty || MeasurementTerm.parse(current)?.isUnitless == false
    }

    /// Ends the calculation with `error` on the display.
    public mutating func fail(_ error: MeasurementError) {
        self = MeasurementEntry()
        errorKey = error.messageKey
    }

    var openParenthesisCount: Int {
        items.reduce(0) { count, item in
            switch item {
            case .open: return count + 1
            case .close: return count - 1
            default: return count
            }
        }
    }

    /// The last space-separated part of the value being typed.
    private var lastPart: Substring {
        current.split(separator: " ", omittingEmptySubsequences: false).last ?? ""
    }

    private var trailingLetters: String {
        String(current.reversed().prefix { $0.isLetter }.reversed())
    }

    private mutating func startFreshIfNeeded() {
        if errorKey != nil {
            self = MeasurementEntry()
        } else if isShowingResult {
            result = nil
            evaluatedItems = nil
        }
    }

    // MARK: Typing

    /// The value being typed ends in `%`, which closes it to more digits.
    private var endsInPercent: Bool { current.hasSuffix("%") }

    public mutating func inputDigit(_ digit: Character) {
        guard digit.isNumber, digit.isASCII, !endsInPercent else { return }
        startFreshIfNeeded()
        multiplyAfterClosedGroupIfNeeded()

        let letters = trailingLetters
        if !letters.isEmpty {
            if let unit = LengthUnit.parse(letters) {
                // `5ft` then 3: the next part of a compound, `5ft 3`. Inches
                // and millimetres have no smaller part, so `5in` takes no
                // more digits.
                guard MeasurementTerm.nextSmaller(after: unit) != nil,
                      current.filter(\.isNumber).count < Self.maxDigits else { return }
                current.append(" ")
            } else {
                current.removeLast(letters.count)
            }
        }

        guard current.filter(\.isNumber).count < Self.maxDigits else { return }
        if current == "0" {
            current = String(digit)
        } else if current == "-0" {
            current = "-" + String(digit)
        } else {
            current.append(digit)
        }
    }

    public mutating func inputDecimal() {
        guard !endsInPercent else { return }
        startFreshIfNeeded()
        multiplyAfterClosedGroupIfNeeded()
        let part = lastPart
        guard !part.contains("."), !part.contains("/"), !part.contains(where: \.isLetter) else { return }
        // A space is waiting for a fraction (`14 `); a decimal makes no sense there.
        guard !current.hasSuffix(" ") else { return }
        if current.isEmpty || current == "-" {
            current.append("0.")
        } else {
            current.append(".")
        }
    }

    /// Space, between the whole number and fraction of `14 5/8`.
    public mutating func inputSpace() {
        guard !endsInPercent else { return }
        let part = lastPart
        guard !part.isEmpty, part.allSatisfy(\.isNumber) || (part.hasPrefix("-") && part.dropFirst().allSatisfy(\.isNumber) && part.count > 1) else { return }
        // A mixed number has one whole part.
        let parts = current.split(separator: " ")
        if parts.count >= 2, parts[parts.count - 2].allSatisfy(\.isNumber) { return }
        current.append(" ")
    }

    /// The fraction bar, inside a number: `5/8`.
    public mutating func inputFractionBar() -> Bool {
        guard !endsInPercent else { return false }
        let part = lastPart.drop { $0 == "-" }
        guard !part.isEmpty, part.allSatisfy(\.isNumber) else { return false }
        current.append("/")
        return true
    }

    /// Attaches `unit` to the value being typed, or swaps the unit it has.
    @discardableResult
    public mutating func inputUnit(_ unit: LengthUnit) -> Bool {
        guard errorKey == nil, !current.isEmpty, !endsInPercent else { return false }
        let letters = trailingLetters
        if !letters.isEmpty {
            current.removeLast(letters.count)
        }
        while let last = current.last, last == " " || last == "." {
            current.removeLast()
        }
        guard let last = current.last, last.isNumber else { return false }
        current.append(unit.symbol)
        return true
    }

    /// A letter typed on a hardware keyboard. As soon as the letters typed
    /// can only mean one unit it is filled in: `i` is `in`, `f` is `ft`, `y`
    /// is `yd`. Typing the rest (`in`, `inch`, `feet`) still works.
    @discardableResult
    public mutating func inputUnitLetter(_ letter: Character) -> Bool {
        guard errorKey == nil, letter.isLetter, !current.isEmpty, !endsInPercent else { return false }
        let letter = Character(letter.lowercased())
        let letters = trailingLetters
        // Worked out on copies, so a letter that is no unit changes nothing.
        var value = current
        var buffer = typedUnitLetters
        if letters.isEmpty {
            while value.last == "." { value.removeLast() }
            guard value.last?.isNumber == true else { return false }
            buffer = ""
        } else if Self.shownUnitLetters(for: buffer) != letters {
            // Letters that did not come from typing, such as a unit key.
            buffer = letters
        }
        var typed = buffer + String(letter)
        if !LengthUnit.isPrefixOfSpelling(typed) {
            // A new unit replaces a finished one: `5m` then `f` starts `ft`.
            guard LengthUnit.isPrefixOfSpelling(String(letter)), !letters.isEmpty else { return false }
            typed = String(letter)
        }
        typedUnitLetters = typed
        value.removeLast(letters.count)
        current = value + Self.shownUnitLetters(for: typed)
        return true
    }

    /// What the display shows for typed unit letters: the unit's symbol once
    /// they spell one or can only grow into one, else the letters as typed
    /// (`mil`, on the way to `mile` or `millimetre`).
    static func shownUnitLetters(for typed: String) -> String {
        if let unit = LengthUnit.parse(typed) { return unit.symbol }
        let units = Set(LengthUnit.spellings.filter { $0.0.hasPrefix(typed.lowercased()) }.map(\.1))
        if units.count == 1, let unit = units.first { return unit.symbol }
        return typed
    }

    /// The value being typed, tidied for committing: trailing partial input
    /// dropped and units written as their symbols. Nil if nothing usable.
    private var committableCurrent: String? {
        if endsInPercent { return MeasurementTerm.percentText(current) }
        var text = current
        while let last = text.last {
            let letters = String(text.reversed().prefix { $0.isLetter }.reversed())
            if !letters.isEmpty, LengthUnit.parse(letters) == nil {
                text.removeLast(letters.count)
            } else if last == " " || last == "/" || last == "." || last == "-" || last == "±" {
                text.removeLast()
            } else {
                break
            }
        }
        guard !text.isEmpty, let term = MeasurementTerm.parse(text) else { return nil }
        return term.canonicalText
    }

    /// `%` after a plain number makes it a percentage: `8 in + 10%`. A
    /// number with a unit cannot be one.
    @discardableResult
    public mutating func inputPercent() -> Bool {
        guard errorKey == nil, !endsInPercent, let term = committableCurrent,
              let percent = MeasurementTerm.percentText(term + "%") else { return false }
        current = percent
        return true
    }

    public mutating func inputOperator(_ op: BinaryOperator) {
        guard errorKey == nil else { return }
        if !current.isEmpty {
            guard let term = committableCurrent else { return }
            items.append(.term(term))
            current = ""
        } else if items.isEmpty {
            guard let result else { return }
            items = [.result(result.length, unit: result.firstUnit)]
            self.result = nil
            evaluatedItems = nil
        } else if case .op? = items.last {
            items.removeLast()
        } else if items.last == .open {
            return
        }
        items.append(.op(op))
    }

    /// A number typed straight after `)` multiplies the group, as on paper:
    /// `(1 ft + 2 in) 3` is `(1 ft + 2 in) × 3`.
    private mutating func multiplyAfterClosedGroupIfNeeded() {
        guard current.isEmpty else { return }
        switch items.last {
        case .close?, .function?: items.append(.op(.multiply))
        default: break
        }
    }

    /// x², √x or 1/x on the value being typed, the group just closed, or the
    /// result on the display.
    public mutating func inputFunction(_ function: MeasurementFunction) {
        guard errorKey == nil else { return }
        if !current.isEmpty {
            guard let term = committableCurrent else { return }
            items.append(.term(term))
            current = ""
        } else if isShowingResult, let result {
            items = [.result(result.length, unit: result.firstUnit)]
            self.result = nil
            evaluatedItems = nil
        } else {
            switch items.last {
            case .term?, .result?, .close?, .function?: break
            default: return
            }
        }
        items.append(.function(function))
    }

    /// The value of the last value or group, for the display while a
    /// function key's result is part of a longer calculation.
    public func lastOperandValue(fallbackUnit: LengthUnit) -> MeasuredLength? {
        guard case .function? = items.last else { return nil }
        var start = items.count - 1
        while start > 0, case .function = items[start] { start -= 1 }
        if items[start] == .close {
            var depth = 0
            while start >= 0 {
                if items[start] == .close { depth += 1 }
                if items[start] == .open { depth -= 1 }
                if depth == 0 { break }
                start -= 1
            }
        }
        guard start >= 0 else { return nil }
        let unit = MeasurementCalculation.firstUnit(in: items) ?? fallbackUnit
        return try? MeasurementCalculation.evaluate(Array(items[start...]), fallbackUnit: unit).get().length
    }

    public mutating func inputParenthesis(_ symbol: Character) {
        guard errorKey == nil else { return }
        if symbol == "(" {
            if isShowingResult {
                result = nil
                evaluatedItems = nil
            }
            // `2(` and `)(` multiply, as in Basic: `2 × (`.
            if !current.isEmpty {
                guard let term = committableCurrent else { return }
                items.append(.term(term))
                current = ""
            }
            switch items.last {
            case nil, .op?, .open?: break
            case .term?, .result?, .close?, .function?: items.append(.op(.multiply))
            }
            items.append(.open)
        } else if symbol == ")" {
            guard openParenthesisCount > 0 else { return }
            if !current.isEmpty {
                guard let term = committableCurrent else { return }
                items.append(.term(term))
                current = ""
            }
            switch items.last {
            case .term?, .result?, .close?, .function?: items.append(.close)
            default: return
            }
        }
    }

    /// The parentheses key: closes a group when one is open and a value
    /// ends it, otherwise opens one.
    public mutating func inputParentheses() {
        let endsWithValue: Bool
        switch items.last {
        case .term?, .result?, .close?, .function?: endsWithValue = true
        default: endsWithValue = !current.isEmpty
        }
        inputParenthesis(openParenthesisCount > 0 && endsWithValue ? ")" : "(")
    }

    public mutating func toggleSign() {
        guard errorKey == nil else { return }
        if !current.isEmpty {
            if current.hasPrefix("-") {
                current.removeFirst()
            } else {
                current = "-" + current
            }
        } else if isShowingResult, var shown = result {
            shown.length = shown.length.negated
            result = shown
            // `5ft + 2ft =` is not -7ft; the line goes rather than mislead.
            evaluatedItems = nil
        }
    }

    public mutating func backspace() {
        if errorKey != nil {
            self = MeasurementEntry()
            return
        }
        if !current.isEmpty {
            let letters = trailingLetters
            if !letters.isEmpty {
                current.removeLast(letters.count)
            } else {
                current.removeLast()
            }
            if current == "-" { current = "" }
            return
        }
        guard let last = items.popLast() else { return }
        if case .term(let text) = last {
            current = text
        }
    }

    public mutating func clearEntry() {
        if errorKey != nil {
            self = MeasurementEntry()
        } else {
            current = ""
        }
    }

    public mutating func clearAll() {
        self = MeasurementEntry()
    }

    /// Replaces everything with a pasted or recalled calculation. The last
    /// value becomes the one being typed, so it can still be given a unit.
    public mutating func load(_ loaded: [MeasurementItem]) {
        self = MeasurementEntry()
        items = loaded
        if case .term(let text)? = items.last {
            items.removeLast()
            current = text
        }
    }

    /// Evaluates what has been entered. Returns the new result, or nil when
    /// there was nothing to evaluate or it failed (see `errorKey`).
    @discardableResult
    public mutating func evaluate(fallbackUnit: LengthUnit) -> MeasurementResult? {
        guard errorKey == nil else { return nil }
        var calculation = items
        if !current.isEmpty {
            if let term = committableCurrent {
                calculation.append(.term(term))
            } else if current.contains(where: \.isNumber) {
                // A value that cannot be read (`1/0`) is an error, not
                // something to leave out of the sum.
                self = MeasurementEntry()
                errorKey = MeasurementError.invalidInput.messageKey
                return nil
            }
        }
        while let last = calculation.last {
            if case .op = last { calculation.removeLast() } else if last == .open { calculation.removeLast() } else { break }
        }
        let open = calculation.reduce(0) { $0 + ($1 == .open ? 1 : $1 == .close ? -1 : 0) }
        if open > 0 { calculation += Array(repeating: .close, count: open) }
        guard !calculation.isEmpty else { return nil }
        if calculation.count == 1, case .result = calculation[0] { return nil }

        switch MeasurementCalculation.evaluate(calculation, fallbackUnit: fallbackUnit) {
        case .success(let evaluated):
            result = evaluated
            evaluatedItems = calculation
            items = []
            current = ""
            return evaluated
        case .failure(let error):
            self = MeasurementEntry()
            errorKey = error.messageKey
            return nil
        }
    }
}

// MARK: - Paste

public enum MeasurementPaste {
    /// Parses pasted text such as `1in + 55mm + 1.4"` or `5' 3 1/2"` into a
    /// calculation. Text after `=` is ignored. Nil when it does not read as a
    /// Measure-mode calculation.
    ///
    /// Grouping separators are removed only where they group digits in
    /// threes, so the Swiss `1'234` is a number while `5'` is five feet.
    public static func items(
        from text: String,
        numberStyle: NumberFormatStyle,
        localSpellings: String = localized("measure.paste.spellings")
    ) -> [MeasurementItem]? {
        var source = LengthUnit.englishSpellings(in: MeasurementFractionText.plain(text), localSpellings: localSpellings)
        // A copied operation ends `= 3.17in`, or `≈ 3.17in` when rounded.
        if let relation = source.firstIndex(where: { $0 == "=" || $0 == "≈" }) {
            source = String(source[..<relation])
        }
        source = normalizedNumbers(source, numberStyle: numberStyle)

        var items: [MeasurementItem] = []
        var term = ""

        // A `√` or `∛` before a number or bracket waits for what it applies to.
        var pendingRoots: [(depth: Int, root: MeasurementFunction)] = []
        var depth = 0

        func flushTerm() -> Bool {
            let trimmed = term.trimmingCharacters(in: .whitespaces)
            term = ""
            guard !trimmed.isEmpty else { return true }
            defer {
                if let pending = pendingRoots.last, pending.depth == depth {
                    pendingRoots.removeLast()
                    items.append(.function(pending.root))
                }
            }
            // `77.44 m²`, `8 m³`: an area or volume, a unit with ² or ³
            // written against it.
            if let last = trimmed.last, last == "²" || last == "³" {
                let power = last == "²" ? 2 : 3
                // A plain number squared or cubed (`3²`), as the operation
                // line writes x² on a number.
                if let plain = MeasurementTerm.parse(canonicalSpacing(String(trimmed.dropLast()))),
                   plain.isUnitless, plain.explicitTolerance == nil {
                    items.append(.term(plain.canonicalText))
                    items.append(.function(power == 2 ? .square : .cube))
                    return true
                }
                guard let parsed = MeasurementTerm.parse(canonicalSpacing(String(trimmed.dropLast()))),
                      parsed.components.count == 1, let unit = parsed.components[0].unit,
                      parsed.explicitTolerance == nil else { return false }
                var size: Decimal = 1
                for _ in 0..<power { size *= unit.millimetres }
                let value = parsed.scalarValue * size
                items.append(.result(MeasuredLength(millimetres: value, power: power), unit: unit))
                return true
            }
            if trimmed.hasSuffix("%") {
                guard let percent = MeasurementTerm.percentText(canonicalSpacing(trimmed).replacingOccurrences(of: " %", with: "%")) else { return false }
                items.append(.term(percent))
                return true
            }
            guard let parsed = MeasurementTerm.parse(canonicalSpacing(trimmed)) else { return false }
            items.append(.term(parsed.canonicalText))
            return true
        }

        func lastIsValue() -> Bool {
            switch items.last {
            case .term?, .result?, .close?, .function?: return true
            default: return false
            }
        }

        let characters = Array(source)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            let hasTerm = !term.trimmingCharacters(in: .whitespaces).isEmpty
            let previousIsSpace = index > 0 && characters[index - 1] == " "
            let nextIsSpace = index + 1 < characters.count && characters[index + 1] == " "
            var op: BinaryOperator?
            switch character {
            case "+": op = .add
            case "−", "-":
                if hasTerm || lastIsValue() { op = .subtract } else { term.append("-") }
            case "×", "*", "x", "X":
                if character == "x" || character == "X" {
                    if previousIsSpace && nextIsSpace { op = .multiply } else { term.append(character) }
                } else {
                    op = .multiply
                }
            case "÷": op = .divide
            case "/":
                if term.trimmingCharacters(in: .whitespaces) == "1",
                   index + 1 < characters.count, characters[index + 1] == "(" {
                    // `1/(4)`: the operation line's 1/x, applied once the
                    // bracket closes.
                    term = ""
                    pendingRoots.append((depth, .reciprocal))
                } else if previousIsSpace && nextIsSpace {
                    op = .divide
                } else {
                    term.append(character)
                }
            case "(":
                guard flushTerm() else { return nil }
                items.append(.open)
                depth += 1
            case ")":
                guard flushTerm() else { return nil }
                items.append(.close)
                depth -= 1
                if let pending = pendingRoots.last, pending.depth == depth {
                    pendingRoots.removeLast()
                    items.append(.function(pending.root))
                }
            case "²" where !hasTerm || previousIsSpace, "³" where !hasTerm || previousIsSpace:
                // After a space or bracket it squares or cubes: `(8.8 m)²`,
                // `8.8m ²`. Against a unit it is an area or volume: `77.44 m²`.
                guard flushTerm(), lastIsValue() else { return nil }
                items.append(.function(character == "²" ? .square : .cube))
            case "√", "∛":
                guard flushTerm() else { return nil }
                let root: MeasurementFunction = character == "√" ? .squareRoot : .cubeRoot
                if lastIsValue() {
                    items.append(.function(root))
                } else {
                    pendingRoots.append((depth, root))
                }
            case "⁻" where index + 1 < characters.count && characters[index + 1] == "¹":
                guard flushTerm() else { return nil }
                items.append(.function(.reciprocal))
                index += 1
            default:
                term.append(character)
            }
            if let op {
                guard flushTerm() else { return nil }
                items.append(.op(op))
            }
            index += 1
        }
        guard flushTerm(), !items.isEmpty else { return nil }
        return items
    }

    /// Puts a pasted term in canonical spacing: units against their number
    /// (`55 mm` → `55mm`), single spaces elsewhere.
    static func canonicalSpacing(_ text: String) -> String {
        var pieces = separatedCompoundParts(text).split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var index = 1
        while index < pieces.count {
            let piece = pieces[index]
            let isUnit = LengthUnit.parse(piece) != nil
            if isUnit, let previousLast = pieces[index - 1].last, previousLast.isNumber {
                pieces[index - 1] += piece
                pieces.remove(at: index)
            } else if piece == "±", index + 1 < pieces.count {
                pieces[index] = "±" + pieces[index + 1]
                pieces.remove(at: index + 1)
                index += 1
            } else {
                index += 1
            }
        }
        // `±0.2 mm` after the merge above is `±0.2mm`.
        return pieces.joined(separator: " ")
    }

    /// A unit followed straight by a number starts the next part of a
    /// compound: `5'3"` → `5' 3"`, `5ft3in` → `5ft 3in`.
    static func separatedCompoundParts(_ text: String) -> String {
        var output = ""
        var previous: Character?
        for character in text {
            if character.isNumber, let previous, previous.isLetter || "'\"′″’”".contains(previous) {
                output.append(" ")
            }
            output.append(character)
            previous = character
        }
        return output
    }

    /// The page's decimal separator becomes `.`, and grouping separators
    /// between groups of three digits are dropped.
    static func normalizedNumbers(_ text: String, numberStyle: NumberFormatStyle) -> String {
        let characters = Array(text)
        let decimal = Character(numberStyle.decimalSeparator)
        let grouping = numberStyle.groupingSeparatorCharacters
        var output = ""
        var index = 0
        while index < characters.count {
            let character = characters[index]
            let previousIsDigit = index > 0 && characters[index - 1].isNumber
            if grouping.contains(character), previousIsDigit,
               isThreeDigitGroup(characters, from: index + 1)
                || (numberStyle == .indian && isIndianTwoDigitGroup(characters, from: index + 1, grouping: grouping)) {
                index += 1
                continue
            }
            if character == decimal, previousIsDigit {
                output.append(".")
            } else if character == ".", decimal != ".", previousIsDigit {
                // A `.` that is not grouping threes is a decimal point anyway.
                output.append(".")
            } else {
                output.append(character)
            }
            index += 1
        }
        return output
    }

    /// Indian grouping puts two digits between separators above the
    /// thousands: the `23` in `1,23,456`.
    private static func isIndianTwoDigitGroup(_ characters: [Character], from start: Int, grouping: Set<Character>) -> Bool {
        guard start + 3 <= characters.count,
              characters[start..<start + 2].allSatisfy(\.isNumber) else { return false }
        return grouping.contains(characters[start + 2])
    }

    private static func isThreeDigitGroup(_ characters: [Character], from start: Int) -> Bool {
        guard start + 3 <= characters.count,
              characters[start..<start + 3].allSatisfy(\.isNumber) else { return false }
        if start + 3 < characters.count {
            let next = characters[start + 3]
            if next.isNumber || next == "/" { return false }
        }
        return true
    }
}

// MARK: - Small fractions

/// Writes fractions with superscript and subscript digits around the
/// fraction slash, so `5 1/4` shows as `5¹⁄₄`, and turns them back to plain
/// text for copying and pasting.
public enum MeasurementFractionText {
    private static let superscripts: [Character] = ["⁰", "¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹"]
    private static let subscripts: [Character] = ["₀", "₁", "₂", "₃", "₄", "₅", "₆", "₇", "₈", "₉"]
    private static let slash: Character = "\u{2044}"
    private static let pattern = try! NSRegularExpression(pattern: "(?:(?<=\\d) )?(\\d+)/(\\d+)")

    /// `2 ft 5 1/4 in ±1/16` becomes `2 ft 5¹⁄₄ in ±¹⁄₁₆`.
    public static func small(_ text: String) -> String {
        let source = text as NSString
        var output = text
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: source.length)).reversed() {
            let numerator = source.substring(with: match.range(at: 1))
            let denominator = source.substring(with: match.range(at: 2))
            let fraction = String(numerator.map { mapped($0, to: superscripts) })
                + String(slash)
                + String(denominator.map { mapped($0, to: subscripts) })
            guard let range = Range(match.range, in: output) else { continue }
            output.replaceSubrange(range, with: fraction)
        }
        return output
    }

    /// `2 ft 5¹⁄₄ in` becomes `2 ft 5 1/4 in`. Other text is unchanged.
    public static func plain(_ text: String) -> String {
        guard text.contains(slash) else { return text }
        var output = ""
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if superscripts.contains(character) {
                var end = index
                while end < text.endIndex, superscripts.contains(text[end]) { end = text.index(after: end) }
                guard end < text.endIndex, text[end] == slash else {
                    output.append(character)
                    index = text.index(after: index)
                    continue
                }
                var denominatorEnd = text.index(after: end)
                while denominatorEnd < text.endIndex, subscripts.contains(text[denominatorEnd]) {
                    denominatorEnd = text.index(after: denominatorEnd)
                }
                let numerator = text[index..<end].map { digit($0, in: superscripts) }
                let denominator = text[text.index(after: end)..<denominatorEnd].map { digit($0, in: subscripts) }
                if let last = output.last, last.isNumber { output.append(" ") }
                output += String(numerator) + "/" + String(denominator)
                index = denominatorEnd
            } else {
                output.append(character)
                index = text.index(after: index)
            }
        }
        return output
    }

    private static func mapped(_ character: Character, to table: [Character]) -> Character {
        guard let value = character.wholeNumberValue, (0...9).contains(value) else { return character }
        return table[value]
    }

    private static func digit(_ character: Character, in table: [Character]) -> Character {
        guard let value = table.firstIndex(of: character) else { return character }
        return Character(String(value))
    }
}
