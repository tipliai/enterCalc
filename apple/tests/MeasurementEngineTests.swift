import XCTest
@testable import EnterCalcCore

final class MeasurementEngineTests: XCTestCase {
    private func decimal(_ text: String) -> Decimal {
        Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))!
    }

    private func evaluate(_ text: String, fallback: LengthUnit = .inch) -> Result<MeasurementResult, MeasurementError> {
        guard let items = MeasurementPaste.items(from: text, numberStyle: .western) else {
            return .failure(.invalidInput)
        }
        return MeasurementCalculation.evaluate(items, fallbackUnit: fallback)
    }

    // MARK: Units and terms

    func testEveryUnitSpellingParses() {
        for (spelling, unit) in LengthUnit.spellings {
            XCTAssertEqual(LengthUnit.parse(spelling), unit, spelling)
            XCTAssertEqual(LengthUnit.parse(spelling.uppercased()), unit, spelling)
        }
        XCTAssertNil(LengthUnit.parse("furlong"))
    }

    func testTypedValuesAreExact() {
        for text in ["1in", "55mm", "1.4in", "0.8ft", "14 5/8in", "5ft 3 1/2in", "6"] {
            let term = MeasurementTerm.parse(text)
            XCTAssertNotNil(term, text)
            XCTAssertEqual(term?.length(defaultUnit: .inch).worstCaseTolerance, 0, text)
        }
    }

    func testExplicitToleranceTakesTheLastPartsUnit() {
        let cases: [(String, String)] = [
            ("1in ±0.5", "12.7"),
            ("0.8ft ±0.05", "15.24"),
            ("14 5/8in ±1/16", "1.5875"),
            ("5ft 3 1/2in ±1/4", "6.35"),
            ("2ft ±3mm", "3")
        ]
        for (text, tolerance) in cases {
            let term = MeasurementTerm.parse(text)
            XCTAssertNotNil(term, text)
            XCTAssertEqual(term?.length(defaultUnit: .inch).worstCaseTolerance, decimal(tolerance), text)
        }
    }

    func testCompoundFeetAndInchesIsOneValue() throws {
        let term = try XCTUnwrap(MeasurementTerm.parse("5ft 3 1/2in"))
        XCTAssertEqual(term.length(defaultUnit: .millimetre).millimetres, decimal("1612.9"))
    }

    func testUnitlessPartOfACompoundTakesTheNextSmallerUnit() throws {
        let term = try XCTUnwrap(MeasurementTerm.parse("5ft 3"))
        XCTAssertEqual(term.length(defaultUnit: .millimetre).millimetres, decimal("1600.2"))
    }

    func testExplicitToleranceIsKept() throws {
        let term = try XCTUnwrap(MeasurementTerm.parse("55mm ±0.2"))
        XCTAssertEqual(term.length(defaultUnit: .inch).worstCaseTolerance, decimal("0.2"))
        XCTAssertEqual(term.canonicalText, "55mm ±0.2")
    }

    func testMalformedTermsAreRejected() {
        for text in ["5/8/2", "1ft 2ft", "", "mm", "5/", "1.2.3in", "3 4in"] {
            XCTAssertNil(MeasurementTerm.parse(text), text)
        }
    }

    // MARK: The issue's worked example

    /// The issue's tolerances (half the smallest increment of each reading),
    /// written out, since typed values are otherwise exact.
    private let issueExampleWithTolerances = "1in ±0.5 + 55mm ±0.5 + 1.4\" ±0.05 + 0.8' ±0.05 + 14 5/8 ±1/16"

    func testIssueExampleWorstCase() throws {
        let result = try evaluate(issueExampleWithTolerances).get()
        XCTAssertEqual(result.length.millimetres, decimal("731.275"))
        XCTAssertEqual(result.length.worstCaseTolerance, decimal("31.2975"))
        XCTAssertEqual(result.firstUnit, .inch)

        let formatter = MeasurementFormatter(settings: .default, numberStyle: .western)
        XCTAssertEqual(formatter.resultText(result.length, unit: .unit(.inch)), "28.79in")
        XCTAssertEqual(formatter.resultText(result.length, unit: .unit(.millimetre)), "731.28mm")
        XCTAssertTrue(formatter.isApproximate(result.length, unit: .unit(.millimetre)))
    }

    func testIssueExampleRootSumSquare() throws {
        let result = try evaluate(issueExampleWithTolerances).get()
        // 0.79 in, as in the issue.
        let inches = NSDecimalNumber(decimal: result.length.tolerance(.rootSumSquare) / LengthUnit.inch.millimetres).doubleValue
        XCTAssertEqual(inches, 0.79, accuracy: 0.005)
    }

    func testOnlyARoundedResultIsApproximate() throws {
        let formatter = MeasurementFormatter(settings: .default, numberStyle: .western)
        let exact = try evaluate("2in + 6 + 3").get()
        XCTAssertFalse(formatter.isApproximate(exact.length, unit: .unit(.inch)))
        let metric = try evaluate("2mm + 5in").get()
        XCTAssertFalse(formatter.isApproximate(metric.length, unit: .unit(.millimetre)))
        XCTAssertTrue(formatter.isApproximate(metric.length, unit: .unit(.inch)))
    }

    func testIssueExampleInEveryResultUnit() throws {
        let result = try evaluate("1in + 55mm + 1.4\" + 0.8' + 14 5/8").get()
        var settings = MeasurementDisplaySettings.default
        let formatter = MeasurementFormatter(settings: settings, numberStyle: .western)
        let expected: [MeasurementOutputUnit: String] = [
            .unit(.millimetre): "731.28mm",
            .unit(.centimetre): "73.13cm",
            .unit(.metre): "0.73m",
            .unit(.kilometre): "0.00km",
            .unit(.inch): "28.79in",
            .unit(.foot): "2.40ft",
            .unit(.yard): "0.80yd",
            .unit(.mile): "0.00mi",
        ]
        for unit in MeasurementOutputUnit.allCases {
            XCTAssertEqual(formatter.resultText(result.length, unit: unit), expected[unit], unit.id)
        }
    }

    // MARK: Operations

    func testMultiplyAndDivideByAPlainNumber() throws {
        let tripled = try evaluate("3 × 2' 4\"").get()
        XCTAssertEqual(tripled.length.millimetres, decimal("2133.6"))   // 7ft
        XCTAssertEqual(tripled.length.worstCaseTolerance, 0)

        let scaled = try evaluate("3 × 2ft ±1/8").get()
        XCTAssertEqual(scaled.length.worstCaseTolerance, decimal("114.3")) // 3 × ±1/8ft

        let quartered = try evaluate("96\" ÷ 4").get()
        XCTAssertEqual(quartered.length.millimetres, decimal("609.6"))  // 24in
    }

    func testLengthTimesLengthIsAnArea() throws {
        let area = try evaluate("2ft × 3ft").get()
        XCTAssertEqual(area.length.power, 2)
        XCTAssertEqual(area.length.millimetres, decimal("557418.24")) // 6ft²
        // An area divided by a length is a length again.
        let side = try evaluate("2ft × 3ft ÷ 2ft").get()
        XCTAssertEqual(side.length.power, 1)
        XCTAssertEqual(side.length.millimetres, decimal("914.4")) // 3ft
        // Three lengths make a volume; a length plus an area, or a fourth
        // length, do not go together.
        XCTAssertEqual(try evaluate("2ft × 3ft × 1ft").get().length.power, 3)
        XCTAssertEqual(evaluate("2ft × 3ft + 1ft").failureValue, .mismatchedUnits)
        XCTAssertEqual(evaluate("2ft × 3ft × 1ft × 1ft").failureValue, .mismatchedUnits)
        XCTAssertEqual(evaluate("2ft ÷ 3in").failureValue, .divideByLength)
        XCTAssertEqual(evaluate("2ft ÷ 0").failureValue, .divideByZero)
    }

    func testUnitlessValuesTakeTheFirstUnitEntered() throws {
        let result = try evaluate("10cm + 5").get()
        XCTAssertEqual(result.length.millimetres, 150)
        XCTAssertEqual(result.firstUnit, .centimetre)
    }

    func testUnitlessCalculationsUseTheFallbackUnit() throws {
        let result = try evaluate("2 + 3", fallback: .millimetre).get()
        XCTAssertEqual(result.length.millimetres, 5)
        XCTAssertNil(result.firstUnit)
    }

    func testSubtractionAddsTolerances() throws {
        let result = try evaluate("10in ±1/2 - 4in ±1/2").get()
        XCTAssertEqual(result.length.millimetres, decimal("152.4"))
        XCTAssertEqual(result.length.worstCaseTolerance, decimal("25.4"))
    }

    // MARK: Formatting

    func testFractionResultsRoundToTheNearestStep() throws {
        let result = try evaluate(issueExampleWithTolerances).get()
        var settings = MeasurementDisplaySettings.default
        settings.usesFractions = true
        settings.setPrecision(.fraction(16), for: .inch)
        settings.setPrecision(.fraction(16), for: .foot)
        let formatter = MeasurementFormatter(settings: settings, numberStyle: .western)
        // 28.7904 in is nearest 28 13/16.
        XCTAssertEqual(formatter.resultText(result.length, unit: .unit(.inch)), "28 13/16in")
        XCTAssertEqual(formatter.resultText(result.length, unit: .unit(.foot)), "2ft 4 13/16in")
    }

    func testFeetWithFractionsAreWrittenAsFeetAndInches() {
        var settings = MeasurementDisplaySettings.default
        let length = MeasuredLength(millimetres: decimal("742.95")) // 2 ft 5 1/4 in
        XCTAssertEqual(MeasurementFormatter(settings: settings, numberStyle: .western)
            .resultText(length, unit: .unit(.foot)), "2.44ft")

        settings.usesFractions = true
        settings.setPrecision(.fraction(16), for: .inch)
        settings.setPrecision(.fraction(16), for: .foot)
        XCTAssertEqual(settings.toleranceUnit(for: .unit(.foot)), .inch)
        XCTAssertEqual(MeasurementFormatter(settings: settings, numberStyle: .western)
            .resultText(length, unit: .unit(.foot)), "2ft 5 1/4in")
        XCTAssertEqual(MeasurementFormatter(settings: settings, numberStyle: .western)
            .resultText(MeasuredLength(millimetres: decimal("127")), unit: .unit(.foot)), "5in")
        XCTAssertFalse(MeasurementOutputUnit.unit(.yard).supportsFractions)
    }

    func testFeetAndInchesCarriesARoundedTwelveInches() {
        var settings = MeasurementDisplaySettings.default
        settings.usesFractions = true
        settings.setPrecision(.fraction(2), for: .foot)
        let formatter = MeasurementFormatter(settings: settings, numberStyle: .western)
        // 11.9 in rounds to 12 in, which is a whole foot.
        let length = MeasuredLength(millimetres: decimal("302.26"))
        XCTAssertEqual(formatter.resultText(length, unit: .unit(.foot)), "1ft")
    }

    func testFractionsAreShownSmallAndCopiedPlain() throws {
        let shown = MeasurementFractionText.small("2 ft 5 1/4 in ±13/16")
        XCTAssertEqual(shown, "2 ft 5¹⁄₄ in ±¹³⁄₁₆")
        XCTAssertEqual(MeasurementFractionText.plain(shown), "2 ft 5 1/4 in ±13/16")
        XCTAssertEqual(MeasurementFractionText.small("1,234.5mm"), "1,234.5mm")
        XCTAssertEqual(MeasurementFractionText.small("5ft 3 1/"), "5ft 3 1/")

        let pasted = try evaluate("2 ft + 5¹⁄₄ in").get()
        XCTAssertEqual(pasted.length.millimetres, decimal("742.95"))
    }

    func testFormattingFollowsTheNumberStyle() {
        var settings = MeasurementDisplaySettings.default
        let formatter = MeasurementFormatter(settings: settings, numberStyle: .european)
        let length = MeasuredLength(millimetres: decimal("1234567.891"))
        XCTAssertEqual(formatter.resultText(length, unit: .unit(.millimetre)), "1.234.567,89mm")
        XCTAssertEqual(formatter.termText("1.4in"), "1,4in")
        XCTAssertEqual(formatter.termText("14 5/8in"), "14 5/8in")
    }

    func testNegativeResults() throws {
        let result = try evaluate("1in - 3in").get()
        var settings = MeasurementDisplaySettings.default
        let formatter = MeasurementFormatter(settings: settings, numberStyle: .western)
        XCTAssertEqual(formatter.resultText(result.length, unit: .unit(.inch)), "-2.00in")
    }

    // MARK: Paste

    func testPasteReadsLocaleDecimalSeparators() throws {
        let items = try XCTUnwrap(MeasurementPaste.items(from: "1,4\" + 2 mm", numberStyle: .european))
        XCTAssertEqual(items, [.term("1.4in"), .op(.add), .term("2mm")])
    }

    func testPasteTellsSwissGroupingFromFeet() throws {
        let grouped = try XCTUnwrap(MeasurementPaste.items(from: "1'234 mm", numberStyle: .swiss))
        XCTAssertEqual(grouped, [.term("1234mm")])

        let feet = try XCTUnwrap(MeasurementPaste.items(from: "5' 3 1/2\"", numberStyle: .swiss))
        XCTAssertEqual(feet, [.term("5ft 3 1/2in")])
    }

    func testPasteIgnoresTheResultAfterEquals() throws {
        let items = try XCTUnwrap(MeasurementPaste.items(from: "1in + 55mm = 3.17 in ±0.52", numberStyle: .western))
        XCTAssertEqual(items, [.term("1in"), .op(.add), .term("55mm")])
    }

    func testPasteRejectsAmbiguousInput() {
        XCTAssertNil(MeasurementPaste.items(from: "1'2'", numberStyle: .western))
        XCTAssertNil(MeasurementPaste.items(from: "5/8/2", numberStyle: .western))
    }

    // MARK: Entry

    func testTypingTheIssueExample() throws {
        var entry = MeasurementEntry()
        entry.inputDigit("1"); entry.inputUnit(.inch); entry.inputOperator(.add)
        entry.inputDigit("5"); entry.inputDigit("5"); entry.inputUnit(.millimetre); entry.inputOperator(.add)
        entry.inputDigit("1"); entry.inputDecimal(); entry.inputDigit("4"); entry.inputUnit(.inch); entry.inputOperator(.add)
        entry.inputDigit("0"); entry.inputDecimal(); entry.inputDigit("8"); entry.inputUnit(.foot); entry.inputOperator(.add)
        entry.inputDigit("1"); entry.inputDigit("4"); entry.inputSpace(); entry.inputDigit("5")
        XCTAssertTrue(entry.inputFractionBar())
        entry.inputDigit("8")

        let result = try XCTUnwrap(entry.evaluate(fallbackUnit: .millimetre))
        XCTAssertEqual(result.length.millimetres, decimal("731.275"))
        XCTAssertTrue(entry.isShowingResult)
        XCTAssertEqual(entry.evaluatedItems?.last, .term("14 5/8"))
    }

    func testTappingAnotherUnitSwapsIt() {
        var entry = MeasurementEntry()
        entry.inputDigit("5")
        entry.inputUnit(.inch)
        entry.inputUnit(.centimetre)
        XCTAssertEqual(entry.current, "5cm")
    }

    func testDigitsAfterAUnitStartTheNextPartOfACompound() {
        var entry = MeasurementEntry()
        entry.inputDigit("5"); entry.inputUnit(.foot); entry.inputDigit("3"); entry.inputUnit(.inch)
        XCTAssertEqual(entry.current, "5ft 3in")
    }

    func testTypedUnitLetters() {
        var entry = MeasurementEntry()
        entry.inputDigit("5")
        XCTAssertTrue(entry.inputUnitLetter("m"))
        XCTAssertTrue(entry.inputUnitLetter("m"))
        XCTAssertEqual(entry.current, "5mm")
        XCTAssertFalse(entry.inputUnitLetter("q"))

        var feet = MeasurementEntry()
        feet.inputDigit("2"); feet.inputUnitLetter("f"); feet.inputUnitLetter("t")
        feet.inputOperator(.add)
        XCTAssertEqual(feet.items, [.term("2ft"), .op(.add)])
    }

    func testAPartialUnitIsDroppedWhenCommitted() {
        var entry = MeasurementEntry()
        // `mil` could still be miles or millimetres.
        entry.inputDigit("2"); entry.inputUnitLetter("m"); entry.inputUnitLetter("i"); entry.inputUnitLetter("l")
        XCTAssertEqual(entry.current, "2mil")
        entry.inputOperator(.add)
        XCTAssertEqual(entry.items, [.term("2"), .op(.add)])
    }

    func testOneLetterFillsInTheUnit() {
        for (letter, unit) in [("i", "in"), ("f", "ft"), ("y", "yd"), ("c", "cm"), ("k", "km"), ("I", "in"), ("F", "ft")] {
            var entry = MeasurementEntry()
            entry.inputDigit("5")
            XCTAssertTrue(entry.inputUnitLetter(Character(letter)))
            XCTAssertEqual(entry.current, "5" + unit, letter)
        }
        // `m` is metres already; a second `m` makes millimetres, `i` miles.
        var metres = MeasurementEntry()
        metres.inputDigit("5"); metres.inputUnitLetter("m")
        XCTAssertEqual(metres.current, "5m")
        metres.inputUnitLetter("i")
        XCTAssertEqual(metres.current, "5mi")
    }

    func testTypingTheWholeUnitStillWorks() {
        for word in ["in", "inch", "inches", "ft", "feet", "foot", "yd", "yards", "mm", "mile"] {
            var entry = MeasurementEntry()
            entry.inputDigit("5")
            for letter in word { XCTAssertTrue(entry.inputUnitLetter(letter), word) }
            XCTAssertEqual(entry.current, "5" + LengthUnit.parse(word)!.symbol, word)
        }
    }

    func testAFilledInUnitThenADigitStartsTheNextPart() {
        var entry = MeasurementEntry()
        entry.inputDigit("5"); entry.inputUnitLetter("f"); entry.inputDigit("3"); entry.inputUnitLetter("i")
        XCTAssertEqual(entry.current, "5ft 3in")
    }

    func testAResultCarriesIntoTheNextCalculation() throws {
        var entry = MeasurementEntry()
        entry.inputDigit("2"); entry.inputUnit(.foot)
        let first = try XCTUnwrap(entry.evaluate(fallbackUnit: .inch))
        entry.inputOperator(.add)
        entry.inputDigit("6"); entry.inputUnit(.inch)
        let second = try XCTUnwrap(entry.evaluate(fallbackUnit: .inch))
        XCTAssertEqual(second.length.millimetres, decimal("762"))
        XCTAssertEqual(second.length.worstCaseTolerance, first.length.worstCaseTolerance)
        XCTAssertEqual(second.firstUnit, .foot)
    }

    func testBackspaceRemovesAWholeUnitAndReopensACommittedValue() {
        var entry = MeasurementEntry()
        entry.inputDigit("5"); entry.inputUnit(.millimetre)
        entry.backspace()
        XCTAssertEqual(entry.current, "5")

        entry.inputOperator(.add)
        entry.backspace()
        entry.backspace()
        XCTAssertEqual(entry.current, "5")
        XCTAssertTrue(entry.items.isEmpty)
    }

    func testParenthesesGroup() throws {
        var entry = MeasurementEntry()
        entry.inputParentheses()
        entry.inputDigit("1"); entry.inputUnit(.foot); entry.inputOperator(.add)
        entry.inputDigit("6"); entry.inputUnit(.inch)
        entry.inputParentheses()
        entry.inputOperator(.multiply)
        entry.inputDigit("2")
        let result = try XCTUnwrap(entry.evaluate(fallbackUnit: .inch))
        XCTAssertEqual(result.length.millimetres, decimal("914.4"))
    }

    func testAnErrorClearsOnTheNextDigit() {
        var entry = MeasurementEntry()
        entry.inputDigit("2"); entry.inputUnit(.foot); entry.inputOperator(.multiply)
        entry.inputDigit("3"); entry.inputUnit(.foot); entry.inputOperator(.multiply)
        entry.inputDigit("4"); entry.inputUnit(.foot); entry.inputOperator(.multiply)
        entry.inputDigit("5"); entry.inputUnit(.foot)
        // Past a volume is more than Measure mode does.
        XCTAssertNil(entry.evaluate(fallbackUnit: .inch))
        XCTAssertEqual(entry.errorKey, "error.measure.units")
        entry.inputDigit("4")
        XCTAssertNil(entry.errorKey)
        XCTAssertEqual(entry.current, "4")
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
