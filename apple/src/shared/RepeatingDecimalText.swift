import Foundation

/// Marks a rounded result that a calculation carries on from, so the
/// operation line does not pass 33.33333333333333 off as exact: the digits
/// that repeat get a bar over them and an ellipsis follows (`33.3̅…`,
/// `0.1̅4̅2̅8̅5̅7̅…`). A number cut off with no repeat in sight gets only the
/// ellipsis (`1.414213562373095…`).
///
/// Only the operation line drawn on screen is marked. Copying, history and
/// VoiceOver keep the full digits, so a copied calculation pastes back
/// exactly and speech still says "repeating" (#145).
public enum RepeatingDecimalText {
    /// U+0305 COMBINING OVERLINE, drawn over the digit before it.
    public static let bar: Character = "\u{0305}"
    static let barScalar: Unicode.Scalar = "\u{0305}"
    public static let ellipsis = "…"
    /// The longest repeating group looked for: 1/7 repeats six digits.
    static let longestPeriod = 6

    /// `text` with every number that `isRoundedResult` claims marked.
    /// Numbers are read in `numberStyle`, with its grouping and decimal
    /// separators; their value is passed without its sign.
    public static func marked(
        _ text: String,
        numberStyle: NumberFormatStyle,
        isRoundedResult: (Decimal) -> Bool
    ) -> String {
        let characters = Array(text)
        let decimal = Character(numberStyle.decimalSeparator)
        let grouping = numberStyle.groupingSeparatorCharacters
        var output = ""
        var index = 0
        while index < characters.count {
            guard characters[index].isASCIIDigit else {
                output.append(characters[index])
                index += 1
                continue
            }
            // A number: digits, a grouping separator between digits, and one
            // decimal separator before a digit.
            let numberStart = index
            var end = index
            var separatorIndex: Int?
            while end < characters.count {
                let character = characters[end]
                let nextIsDigit = end + 1 < characters.count && characters[end + 1].isASCIIDigit
                if character.isASCIIDigit {
                    end += 1
                } else if character == decimal, separatorIndex == nil, nextIsDigit {
                    separatorIndex = end
                    end += 1
                } else if grouping.contains(character), separatorIndex == nil, nextIsDigit {
                    end += 1
                } else {
                    break
                }
            }
            let number = Array(characters[numberStart..<end])
            index = end
            // An exponent follows: the mantissa alone is not the value.
            let isExponent = end < characters.count && (characters[end] == "e" || characters[end] == "E")
            guard let separatorIndex, !isExponent,
                  let value = value(of: number, grouping: grouping),
                  isRoundedResult(value) else {
                output += String(number)
                continue
            }
            let splitAt = separatorIndex - numberStart
            let whole = String(number[...splitAt])
            let fraction = Array(number[(splitAt + 1)...])
            output += whole + markedFraction(fraction)
        }
        return output
    }

    /// The fraction's digits with the repeating group barred and an ellipsis
    /// after it, or the digits and an ellipsis when nothing repeats.
    static func markedFraction(_ fraction: [Character]) -> String {
        guard let (start, length) = repeatingGroup(in: fraction) else {
            return String(fraction) + ellipsis
        }
        var output = String(fraction[..<start])
        for digit in fraction[start..<(start + length)] {
            output.append(digit)
            output.append(bar)
        }
        return output + ellipsis
    }

    /// Where the fraction's closing repeating group starts and how long it is
    /// (1 to 6 digits), from a fraction cut off at the display's precision.
    /// Its last digit may have been rounded, so it is checked against the
    /// digit the group would put there, or one more: `…6667`, `…1429`.
    static func repeatingGroup(in fraction: [Character]) -> (start: Int, length: Int)? {
        let digits = fraction.compactMap(\.wholeNumberValue)
        guard digits.count == fraction.count, digits.count >= 4,
              let last = digits.last else { return nil }
        let body = Array(digits.dropLast())
        for period in 1...longestPeriod {
            var start = body.count - period
            while start > 0, body[start - 1] == body[start - 1 + period] {
                start -= 1
            }
            let span = body.count - start
            // Seen at least twice over, and over enough digits to mean it.
            guard span >= 2 * period, span >= 3 else { continue }
            // A run of zeros is the end of a number, not a repeat.
            if period == 1, body[start] == 0 { return nil }
            let expected = body[start + span % period]
            guard last == expected || last == expected + 1 else { continue }
            return (start, period)
        }
        return nil
    }

    /// The number's value, read without its grouping separators.
    private static func value(of number: [Character], grouping: Set<Character>) -> Decimal? {
        var plain = ""
        for character in number where !grouping.contains(character) {
            plain.append(character.isASCIIDigit ? character : ".")
        }
        return Decimal(string: plain, locale: Locale(identifier: "en_US_POSIX"))
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
