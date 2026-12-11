import SwiftUI

/// Draws display text with the numbers dominant: unit symbols (`mm`, `in`,
/// `ft`…) smaller than the digits, and fractions (`5¹⁄₄`) stacked small enough
/// that the whole fraction fits within the height of the main digits.
///
/// Measure mode uses it now (#139); it is meant to be reused for other small
/// annotations on numbers, such as a scientific mode's exponents.
public enum DisplayRichText {
    /// Unit symbols on a result line, as a fraction of its font size.
    public static let unitScale: CGFloat = 0.6
    /// On the smaller operation lines, where 0.6 would be hard to read.
    public static let operationUnitScale: CGFloat = 0.75

    /// Numerator and denominator digits, as a fraction of the font size.
    static let fractionDigitScale: CGFloat = 0.5
    /// How far the numerator is raised: its top then meets the top of the
    /// full-size digits.
    static let numeratorRise: CGFloat = 0.36
    static let slashRise: CGFloat = 0.08

    /// Unit symbols, and their squares and cubes for areas and volumes.
    private static let symbols = Set(LengthUnit.allCases.flatMap { [$0.symbol, $0.symbol + "²", $0.symbol + "³"] })
    private static let superscripts = Array("⁰¹²³⁴⁵⁶⁷⁸⁹")
    private static let subscripts = Array("₀₁₂₃₄₅₆₇₈₉")
    private static let slash: Character = "\u{2044}"

    /// `text` as a `Text` at `fontSize`; with `styled`, units and fractions
    /// are drawn small, otherwise it is plain verbatim text.
    public static func text(_ text: String, styled: Bool, fontSize: CGFloat, unitScale: CGFloat) -> Text {
        guard styled else { return barred(text) }
        return Text(attributed(text, fontSize: fontSize, unitScale: unitScale))
    }

    /// `text` with its repeating digits (`3̅`, marked by
    /// `RepeatingDecimalText`) under one solid bar, drawn by
    /// `repeatingDecimalBars()`. Before iOS 18 and macOS 15 the font draws
    /// each digit's own bar instead, with small gaps between them.
    static func barred(_ text: String) -> Text {
        guard text.unicodeScalars.contains(RepeatingDecimalText.barScalar) else { return Text(verbatim: text) }
        if #available(iOS 18.0, macOS 15.0, *) {
            return solidBarred(text)
        }
        return Text(verbatim: text)
    }

    @available(iOS 18.0, macOS 15.0, *)
    private static func solidBarred(_ text: String) -> Text {
        var result = Text(verbatim: "")
        var plain = ""
        var digits = ""
        func flushPlain() {
            guard !plain.isEmpty else { return }
            result = result + Text(verbatim: plain)
            plain = ""
        }
        func flushDigits() {
            guard !digits.isEmpty else { return }
            result = result + Text(verbatim: digits).customAttribute(RepeatingDecimalBar())
            digits = ""
        }
        for character in text {
            let scalars = character.unicodeScalars
            if scalars.contains(RepeatingDecimalText.barScalar) {
                flushPlain()
                digits.unicodeScalars.append(contentsOf: scalars.filter { $0 != RepeatingDecimalText.barScalar })
            } else {
                flushDigits()
                plain.append(character)
            }
        }
        flushDigits()
        flushPlain()
        return result
    }

    /// Whether `text` reads as a Measure-mode value, for history rows, which
    /// do not record the mode they came from.
    public static func looksLikeMeasurement(_ text: String) -> Bool {
        text.contains(slash) || text.split(whereSeparator: \.isWhitespace).contains { unitSplit(String($0)) != nil }
    }

    /// A word that is a unit, or a number with its unit against it (`8ft`),
    /// split into the number and the unit: ("8", "ft"), ("", "in").
    static func unitSplit(_ word: String) -> (number: String, unit: String)? {
        if symbols.contains(word) { return ("", word) }
        var index = word.index(after: word.startIndex)
        while index < word.endIndex {
            let before = word[word.index(before: index)]
            if before.isNumber || subscripts.contains(before), symbols.contains(String(word[index...])) {
                return (String(word[..<index]), String(word[index...]))
            }
            index = word.index(after: index)
        }
        return nil
    }

    static func attributed(_ text: String, fontSize: CGFloat, unitScale: CGFloat) -> AttributedString {
        let fractionFont = EnterCalcFont.appFont(size: fontSize * fractionDigitScale)
        var result = AttributedString()
        var word = ""

        func flushWord() {
            guard !word.isEmpty else { return }
            if let (number, unit) = unitSplit(word) {
                result += AttributedString(number)
                let shown = LengthUnit.parse(unit)?.displaySymbol() ?? unit
                var piece = AttributedString(shown)
                // A prime (`5′`) is a mark on the number, so it keeps the
                // number's size; letters (`ft`) are drawn small.
                if !LengthUnit.isPrime(shown) {
                    piece.font = EnterCalcFont.appFont(size: fontSize * unitScale)
                }
                result += piece
            } else {
                result += AttributedString(word)
            }
            word = ""
        }

        func append(_ string: String, rise: CGFloat) {
            var piece = AttributedString(string)
            piece.font = fractionFont
            if rise != 0 { piece.baselineOffset = fontSize * rise }
            result += piece
        }

        let characters = Array(text)
        /// Whether the superscripts starting at `index` are a fraction's top,
        /// with the fraction slash after them, rather than an exponent (`m²`).
        func isNumerator(at index: Int) -> Bool {
            var next = index
            while next < characters.count, superscripts.contains(characters[next]) { next += 1 }
            return next < characters.count && characters[next] == slash
        }

        for (index, character) in characters.enumerated() {
            if let digit = superscripts.firstIndex(of: character), isNumerator(at: index) {
                flushWord()
                append(String(digit), rise: numeratorRise)
            } else if let digit = subscripts.firstIndex(of: character) {
                flushWord()
                append(String(digit), rise: 0)
            } else if character == slash {
                flushWord()
                append("/", rise: slashRise)
            } else if character.isWhitespace || character == "(" || character == ")" {
                // A bracket ends a word too, so `in)` draws its unit small.
                flushWord()
                result += AttributedString(String(character))
            } else {
                word.append(character)
            }
        }
        flushWord()
        return result
    }
}

/// Marks digits that repeat, for `RepeatingDecimalBarRenderer`.
@available(iOS 18.0, macOS 15.0, *)
struct RepeatingDecimalBar: TextAttribute {}

/// Draws the text, then one solid bar over each run of repeating digits:
/// `0.142857…` with a single line over 142857, not one per digit.
@available(iOS 18.0, macOS 15.0, *)
struct RepeatingDecimalBarRenderer: TextRenderer {
    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                context.draw(run)
                guard run[RepeatingDecimalBar.self] != nil else { continue }
                let bounds = run.typographicBounds
                let baseline = bounds.rect.minY + bounds.ascent
                // Just above the digits, which stand about 0.72 of the
                // ascent high in the app's font.
                // About as heavy as the digits' own strokes, so it reads clearly.
                let thickness = max(1.5, bounds.ascent * 0.11)
                // The full width of the digits and a little past it: the top
                // of a closing 7 reaches beyond the digit's own width.
                let rect = CGRect(
                    x: bounds.rect.minX,
                    y: baseline - bounds.ascent * 0.825 - thickness,
                    width: bounds.rect.width + bounds.ascent * 0.08,
                    height: thickness
                )
                context.fill(Path(roundedRect: rect, cornerRadius: thickness / 2), with: .foreground)
            }
        }
    }
}

public extension View {
    /// Draws the repeating-digit bar of `DisplayRichText` text as one solid
    /// line where the system can (iOS 18, macOS 15).
    @ViewBuilder
    func repeatingDecimalBars() -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            textRenderer(RepeatingDecimalBarRenderer())
        } else {
            self
        }
    }
}
