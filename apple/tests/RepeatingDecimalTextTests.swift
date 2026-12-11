import XCTest
@testable import EnterCalcCore

/// The operation line's marks for a carried-on rounded result: the repeating
/// digits barred, then an ellipsis.
final class RepeatingDecimalTextTests: XCTestCase {
    private let bar = "\u{0305}"

    private func marked(_ text: String, style: NumberFormatStyle = .western, rounded: [String]) -> String {
        let values = Set(rounded.compactMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) })
        return RepeatingDecimalText.marked(text, numberStyle: style) { values.contains($0) }
    }

    func testOneRepeatingDigit() {
        XCTAssertEqual(marked("33.33333333333333 × 3 =", rounded: ["33.33333333333333"]), "33.3\(bar)… × 3 =")
        XCTAssertEqual(marked("0.6666666666666667 × 3 =", rounded: ["0.6666666666666667"]), "0.6\(bar)… × 3 =")
    }

    func testARepeatAfterOtherDigits() {
        XCTAssertEqual(marked("0.1666666666666667 × 6 =", rounded: ["0.1666666666666667"]), "0.16\(bar)… × 6 =")
    }

    func testARepeatingGroup() {
        let group = "1\(bar)4\(bar)2\(bar)8\(bar)5\(bar)7\(bar)"
        XCTAssertEqual(marked("0.1428571428571429 × 7 =", rounded: ["0.1428571428571429"]), "0.\(group)… × 7 =")
        let shifted = "2\(bar)8\(bar)5\(bar)7\(bar)1\(bar)4\(bar)"
        XCTAssertEqual(marked("14.28571428571429 × 7 =", rounded: ["14.28571428571429"]), "14.\(shifted)… × 7 =")
    }

    func testNoRepeatGetsOnlyTheEllipsis() {
        XCTAssertEqual(marked("1.414213562373095 × 2 =", rounded: ["1.414213562373095"]), "1.414213562373095… × 2 =")
        XCTAssertEqual(marked("1.000000000000001 + 1 =", rounded: ["1.000000000000001"]), "1.000000000000001… + 1 =")
    }

    func testOnlyRoundedResultsAreMarked() {
        // Typed, or an exact result: left as it is.
        XCTAssertEqual(marked("1.222222222222222 × 3 =", rounded: []), "1.222222222222222 × 3 =")
        XCTAssertEqual(marked("33.33333333333333 × 3 =", rounded: ["66.66666666666667"]), "33.33333333333333 × 3 =")
        XCTAssertEqual(marked("12 × 3 =", rounded: ["12"]), "12 × 3 =")
    }

    func testGroupedAndCommaNumbers() {
        XCTAssertEqual(
            marked("4,115.333333333333 × 3 =", rounded: ["4115.333333333333"]),
            "4,115.3\(bar)… × 3 ="
        )
        XCTAssertEqual(
            marked("33,33333333333333 × 3 =", style: .european, rounded: ["33.33333333333333"]),
            "33,3\(bar)… × 3 ="
        )
    }

    func testANegativeResultIsMarkedToo() {
        XCTAssertEqual(marked("-33.33333333333333 × 3 =", rounded: ["33.33333333333333"]), "-33.3\(bar)… × 3 =")
    }

    // MARK: View model

    func testCarryingOnFromARoundedResultMarksIt() {
        let viewModel = CalculatorViewModel()
        for digit in "100" { viewModel.inputDigit(String(digit)) }
        viewModel.setOperator(.divide)
        viewModel.inputDigit("3")
        viewModel.evaluate()
        viewModel.setOperator(.multiply)
        viewModel.inputDigit("3")
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "100")
        XCTAssertEqual(viewModel.presentedOperationLine(viewModel.expressionDisplay), "33.3\(bar)… × 3 =")
        // The line itself keeps every digit, for copying and speech.
        XCTAssertEqual(viewModel.expressionDisplay, "33.33333333333333 × 3 =")
    }

    func testATypedRepeatingNumberIsNotMarked() {
        let viewModel = CalculatorViewModel()
        for digit in "1.222222222222222" {
            if digit == "." { viewModel.inputDecimal() } else { viewModel.inputDigit(String(digit)) }
        }
        viewModel.setOperator(.multiply)
        viewModel.inputDigit("3")
        viewModel.evaluate()
        XCTAssertFalse(viewModel.presentedOperationLine(viewModel.expressionDisplay).contains("…"))
    }

    func testMoneyCarriesOnMarked() {
        let viewModel = CalculatorViewModel()
        viewModel.inputCurrencySymbol("$")
        for digit in "100" { viewModel.inputDigit(String(digit)) }
        viewModel.setOperator(.divide)
        viewModel.inputDigit("3")
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "$33.33")
        viewModel.setOperator(.multiply)
        viewModel.inputDigit("3")
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "$100")
        XCTAssertEqual(viewModel.presentedOperationLine(viewModel.expressionDisplay), "33.3\(bar)… × 3 =")
    }

    // A typed number is never marked, even one equal to an earlier result.
    func testATypedNumberEqualToAnEarlierResultIsNotMarked() {
        let viewModel = CalculatorViewModel()
        for key in "100" { viewModel.inputDigit(String(key)) }
        viewModel.setOperator(.divide)
        viewModel.inputDigit("3")
        viewModel.evaluate()
        viewModel.clearAll()
        for key in "33" { viewModel.inputDigit(String(key)) }
        viewModel.inputDecimal()
        for key in "33333333333333" { viewModel.inputDigit(String(key)) }
        viewModel.setOperator(.multiply)
        viewModel.inputDigit("3")
        XCTAssertFalse(viewModel.presentedOperationLine(viewModel.expressionDisplay).contains("…"))
    }

    // A history row keeps its own marks after the next calculation starts.
    func testAHistoryRowKeepsItsBar() throws {
        let viewModel = CalculatorViewModel()
        viewModel.inputDigit("1")
        viewModel.setOperator(.divide)
        viewModel.inputDigit("3")
        viewModel.evaluate()
        viewModel.setOperator(.multiply)
        viewModel.inputDigit("3")
        viewModel.evaluate()
        let row = try XCTUnwrap(viewModel.history.first)
        viewModel.clearAll()
        let line = viewModel.presentedHistoryLine(row.displayExpression, for: row)
        XCTAssertTrue(line.contains("…"), line)
    }
}
