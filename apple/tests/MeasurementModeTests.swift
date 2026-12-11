import XCTest
@testable import EnterCalcCore

/// Measure mode in the view model (#139).
final class MeasurementModeTests: XCTestCase {
    private func makeViewModel() -> CalculatorViewModel {
        let viewModel = CalculatorViewModel()
        viewModel.measurementFallbackUnit = .inch
        return viewModel
    }

    private func type(_ text: String, into viewModel: CalculatorViewModel) {
        for character in text {
            switch character {
            case "0"..."9": viewModel.inputDigit(String(character))
            case ".": viewModel.inputDecimal()
            case " ": viewModel.inputMeasurementSpace()
            case "/": viewModel.inputMeasurementFractionBar()
            case "+": viewModel.setOperator(.add)
            case "-": viewModel.setOperator(.subtract)
            case "*": viewModel.setOperator(.multiply)
            case "'": viewModel.inputMeasurementUnit(.foot)
            case "\"": viewModel.inputMeasurementUnit(.inch)
            case ":": viewModel.setOperator(.divide)
            case "%": viewModel.applyPercent()
            case "(": viewModel.inputParenthesis("(")
            case ")": viewModel.inputParenthesis(")")
            case "=": viewModel.evaluate()
            default: viewModel.inputMeasurementUnitLetter(character)
            }
        }
    }

    // MARK: Parentheses

    func testParenthesesGroupLengths() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("10'+(2'+3'):5=", into: viewModel)
        XCTAssertEqual(viewModel.display, "11.00ft")
        XCTAssertEqual(viewModel.expressionDisplay, "10ft + (2ft + 3ft) ÷ 5 =")
    }

    func testANumberBeforeAGroupMultipliesIt() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("2(3'+6\")=", into: viewModel)
        XCTAssertEqual(viewModel.display, "7.00ft")
        XCTAssertEqual(viewModel.expressionDisplay, "2 × (3ft + 6in) =")
    }

    func testANumberAfterAGroupMultipliesIt() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("(1'+6\")3=", into: viewModel)
        XCTAssertEqual(viewModel.display, "4.50ft")
        XCTAssertEqual(viewModel.expressionDisplay, "(1ft + 6in) × 3 =")
    }

    func testTwoGroupsSideBySideMultiply() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("(1'+6\")(1+2)=", into: viewModel)
        XCTAssertEqual(viewModel.display, "4.50ft")
        XCTAssertEqual(viewModel.expressionDisplay, "(1ft + 6in) × (1 + 2) =")
    }

    func testAGroupOfPlainNumbersIsACount() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("5'*(2+1)=", into: viewModel)
        XCTAssertEqual(viewModel.display, "15.00ft")
        XCTAssertFalse(viewModel.isErrorState)

        // Plain numbers on their own still take the first unit.
        type("2+3=", into: viewModel)
        XCTAssertEqual(viewModel.display, "5.00in")
    }

    func testTheParenthesesKeyOpensAfterAValueAndClosesAGroup() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("2", into: viewModel)
        viewModel.inputParentheses()
        type("1'+1'", into: viewModel)
        viewModel.inputParentheses()
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "4.00ft")
        XCTAssertEqual(viewModel.expressionDisplay, "2 × (1ft + 1ft) =")
    }

    func testAUnitBeforeAClosingBracketIsDrawnSmall() {
        let text = DisplayRichText.attributed("(3 ft + 6 in)", fontSize: 20, unitScale: 0.5)
        let smallRuns = text.runs.filter { $0.font != nil }.map { String(text[$0.range].characters) }
        XCTAssertEqual(smallRuns, ["ft", "in"])
    }

    // MARK: Percent

    func testAddingAPercentAddsAShareOfTheValueBefore() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("8\"+10%=", into: viewModel)
        XCTAssertEqual(viewModel.display, "8.80in")
        XCTAssertEqual(viewModel.expressionDisplay, "8in + 10% =")
        XCTAssertEqual(viewModel.history.first?.expression, "8in + 10%")
    }

    func testAPercentResultInFractions() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        viewModel.setMeasurementSettings(MeasurementDisplaySettings(defaultUsesFractions: true))
        type("8\"+10%=", into: viewModel)
        // 8.8 in is 8 12.8/16 in, so 8 13/16 to the nearest sixteenth.
        XCTAssertEqual(viewModel.display, "8 ¹³⁄₁₆in".replacingOccurrences(of: " ¹", with: "¹"))
        XCTAssertTrue(viewModel.expressionDisplay.hasSuffix("≈"))
    }

    func testSubtractingMultiplyingAndDividingByAPercent() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("10'-25%=", into: viewModel)
        XCTAssertEqual(viewModel.display, "7.50ft")
        type("10'*25%=", into: viewModel)
        XCTAssertEqual(viewModel.display, "2.50ft")
        type("10':50%=", into: viewModel)
        XCTAssertEqual(viewModel.display, "20.00ft")
    }

    func testAPercentOfAGroup() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("(1'+6\")+50%=", into: viewModel)
        XCTAssertEqual(viewModel.display, "2.25ft")
        XCTAssertEqual(viewModel.expressionDisplay, "(1ft + 6in) + 50% =")
    }

    func testOnlyAPlainNumberTakesPercent() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("8\"%", into: viewModel)
        XCTAssertEqual(viewModel.display, "8in")
        // Nothing more can be typed onto a percentage; ⌫ takes the % off.
        viewModel.clearAll()
        type("8\"+10%5", into: viewModel)
        XCTAssertEqual(viewModel.display, "10%")
        viewModel.backspace()
        XCTAssertEqual(viewModel.display, "10")
    }

    func testPastingAPercent() {
        let items = MeasurementPaste.items(from: "8 in + 10 %", numberStyle: .western)
        XCTAssertEqual(items, [.term("8in"), .op(.add), .term("10%")])
    }

    // MARK: Money and lengths

    func testPastingMoneyWithLengthsIsAnError() {
        let viewModel = makeViewModel()
        XCTAssertTrue(viewModel.pastedTextMixesMoneyAndLengths("$5 + 3in"))
        XCTAssertTrue(viewModel.pastedTextMixesMoneyAndLengths("2ft × €4"))
        XCTAssertFalse(viewModel.pastedTextMixesMoneyAndLengths("$5 + $3"))
        XCTAssertFalse(viewModel.pastedTextMixesMoneyAndLengths("5ft + 3in"))
        XCTAssertFalse(viewModel.pastedTextMixesMoneyAndLengths("$12.50"))
    }

    func testACurrencyKeyInTheMiddleOfAMeasurementIsAnError() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("8\"+", into: viewModel)
        viewModel.inputCurrencySymbol("$")
        XCTAssertTrue(viewModel.isMeasurementMode)
        XCTAssertTrue(viewModel.isErrorState)
        XCTAssertEqual(viewModel.display, "Can't mix money and lengths")

        // A value with a unit counts too.
        viewModel.clearAll()
        type("8\"", into: viewModel)
        viewModel.inputCurrencySymbol("$")
        XCTAssertTrue(viewModel.isErrorState)
    }

    func testACurrencyKeyAfterAResultStillSwitchesModes() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("8\"=", into: viewModel)
        viewModel.inputCurrencySymbol("$")
        XCTAssertFalse(viewModel.isMeasurementMode)
        XCTAssertFalse(viewModel.isErrorState)
    }

    // MARK: x², √x and 1/x

    func testSquaringALengthGivesAnArea() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("8.8m", into: viewModel)
        viewModel.square()
        XCTAssertEqual(viewModel.display, "77.44m²")
        XCTAssertEqual(viewModel.measurementResultPower, 2)
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "77.44m²")
        XCTAssertEqual(viewModel.expressionDisplay, "(8.8m)² =")
        XCTAssertEqual(viewModel.history.first?.expression, "8.8m ²")

        // The UNIT pane shows it in other units, squared.
        var settings = viewModel.measurementSettings
        settings.outputUnit = .unit(.foot)
        viewModel.setMeasurementSettings(settings)
        XCTAssertEqual(viewModel.display, "833.56ft²")
        settings.outputUnit = .unit(.mile)
        settings.setPrecision(.decimals(4), for: .mile)
        viewModel.setMeasurementSettings(settings)
        XCTAssertEqual(viewModel.display, "0.0000mi²")
    }

    func testAreasAreDecimalEvenWithFractionsOn() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        viewModel.setMeasurementSettings(MeasurementDisplaySettings(defaultUsesFractions: true))
        type("1 1/2\"", into: viewModel)
        viewModel.square()
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "2.25in²")
    }

    func testTheRootOfAnAreaIsALength() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        // √((3 m)² + (4 m)²), the long side of a 3-4-5 triangle.
        viewModel.inputParenthesis("(")
        type("3m", into: viewModel)
        viewModel.square()
        type("+4m", into: viewModel)
        viewModel.square()
        viewModel.inputParenthesis(")")
        viewModel.squareRoot()
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "5.00m")
        XCTAssertEqual(viewModel.expressionDisplay, "√((3m)² + (4m)²) =")
    }

    func testFunctionKeysOnAResult() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("2'*3'=", into: viewModel)
        XCTAssertEqual(viewModel.display, "6.00ft²")
        viewModel.squareRoot()
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "2.45ft")
    }

    func testUnitsThatDoNotGoTogether() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("3m", into: viewModel)
        viewModel.squareRoot()
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "Can't calculate with these units")

        viewModel.clearAll()
        type("3m", into: viewModel)
        viewModel.reciprocal()
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "Can't divide by a length")
    }

    func testPlainNumbersWorkAsInBasic() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("3", into: viewModel)
        viewModel.square()
        type("*2'=", into: viewModel)
        XCTAssertEqual(viewModel.display, "18.00ft")
        XCTAssertEqual(viewModel.expressionDisplay, "3² × 2ft =")

        type("4", into: viewModel)
        viewModel.reciprocal()
        type("*10'=", into: viewModel)
        XCTAssertEqual(viewModel.display, "2.50ft")
    }

    func testAnAreaComesBackFromHistory() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("8.8m", into: viewModel)
        viewModel.square()
        viewModel.evaluate()
        let items = MeasurementPaste.items(from: "8.8m ²", numberStyle: .western)
        XCTAssertEqual(items, [.term("8.8m"), .function(.square)])
        XCTAssertEqual(MeasurementPaste.items(from: "√(25m²)", numberStyle: .western)?.last, .function(.squareRoot))
    }

    func testTenFeetSquaredIsAnArea() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("10'", into: viewModel)
        viewModel.square()
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "100.00ft²")
    }

    func testCubingALengthGivesAVolumeInAnyUnit() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("2m", into: viewModel)
        viewModel.cube()
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "8.00m³")
        XCTAssertEqual(viewModel.measurementResultPower, 3)
        XCTAssertEqual(viewModel.expressionDisplay, "(2m)³ =")
        var settings = viewModel.measurementSettings
        settings.outputUnit = .unit(.foot)
        viewModel.setMeasurementSettings(settings)
        XCTAssertEqual(viewModel.display, "282.52ft³")
    }

    func testLengthTimesLengthTimesLengthIsAVolume() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("2'*3'*4'=", into: viewModel)
        XCTAssertEqual(viewModel.display, "24.00ft³")
    }

    func testCubeRootOfAVolumeIsALength() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("3m", into: viewModel)
        viewModel.cube()
        viewModel.cubeRoot()
        viewModel.evaluate()
        XCTAssertFalse(viewModel.isErrorState)
        XCTAssertEqual(viewModel.measurementResultPower, 1)
        XCTAssertEqual(viewModel.expressionDisplay, "∛((3m)³) =")
    }

    func testCubeRootOfALengthOrAreaIsAnError() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("8m", into: viewModel)
        viewModel.cubeRoot()
        viewModel.evaluate()
        XCTAssertTrue(viewModel.isErrorState)
        viewModel.clearAll()
        type("8m", into: viewModel)
        viewModel.square()
        viewModel.cubeRoot()
        viewModel.evaluate()
        XCTAssertTrue(viewModel.isErrorState)
    }

    func testCubingAnAreaIsAnError() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("2m", into: viewModel)
        viewModel.square()
        viewModel.cube()
        viewModel.evaluate()
        XCTAssertTrue(viewModel.isErrorState)
    }

    func testBasicCubeAndCubeRoot() {
        let viewModel = CalculatorViewModel()
        viewModel.inputDigit("3")
        viewModel.cube()
        XCTAssertEqual(viewModel.display, "27")
        viewModel.clearAll()
        viewModel.inputDigit("2"); viewModel.inputDigit("7")
        viewModel.cubeRoot()
        XCTAssertEqual(viewModel.display, "3")
        viewModel.clearAll()
        viewModel.inputDigit("8")
        viewModel.toggleSign()
        viewModel.cubeRoot()
        XCTAssertEqual(viewModel.display, "-2")
        viewModel.clearAll()
        viewModel.inputDigit("2")
        viewModel.cube()
        viewModel.setOperator(.add)
        viewModel.inputDigit("1")
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "9")
    }

    func testPastedVolumeAndCubeKeys() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        _ = viewModel.pasteMeasurement("(2 m)³")
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "8.00m³")
        viewModel.clearAll()
        _ = viewModel.pasteMeasurement("∛(8 m³)")
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "2.00m")
    }

    func testTypingAUnitInCurrencyModeSwitchesToMeasure() {
        let viewModel = makeViewModel()
        viewModel.inputCurrencySymbol("$")
        viewModel.inputDigit("2")
        XCTAssertTrue(viewModel.handleMeasurementKey("'"))
        XCTAssertTrue(viewModel.isMeasurementMode)
        XCTAssertNil(viewModel.activeCurrencySymbol)
        XCTAssertEqual(viewModel.display, "2ft")
        // One undo goes back to $2.
        viewModel.undo()
        XCTAssertFalse(viewModel.isMeasurementMode)
        XCTAssertEqual(viewModel.display, "$2")
    }

    func testTypingAUnitLetterInBasicSwitchesToMeasure() {
        let viewModel = makeViewModel()
        viewModel.inputDigit("5")
        XCTAssertTrue(viewModel.handleMeasurementKey("f"))
        XCTAssertTrue(viewModel.isMeasurementMode)
        XCTAssertEqual(viewModel.display, "5ft")
        // `x` still multiplies, and a letter with no number does nothing here.
        let basic = makeViewModel()
        basic.inputDigit("5")
        XCTAssertFalse(basic.handleMeasurementKey("x"))
        XCTAssertFalse(makeViewModel().handleMeasurementKey("f"))
    }

    func testAUnitMidCalculationOrOnMoneyDoesNothing() {
        let money = makeViewModel()
        money.inputCurrencySymbol("$")
        money.inputDigit("2"); money.setOperator(.add); money.inputDigit("2")
        XCTAssertTrue(money.handleMeasurementKey("'"), "swallowed")
        XCTAssertFalse(money.isMeasurementMode)
        XCTAssertEqual(money.display, "$2")

        let result = makeViewModel()
        result.inputCurrencySymbol("$")
        result.inputDigit("2"); result.setOperator(.add); result.inputDigit("2"); result.evaluate()
        XCTAssertTrue(result.handleMeasurementKey("i"))
        XCTAssertFalse(result.isMeasurementMode)

        let basic = makeViewModel()
        basic.inputDigit("2"); basic.setOperator(.add); basic.inputDigit("3")
        XCTAssertTrue(basic.handleMeasurementKey("\""))
        XCTAssertFalse(basic.isMeasurementMode)
    }

    func testTypingACurrencySymbolInMeasureMode() {
        // A plain number becomes money.
        let plain = makeViewModel()
        plain.setMeasurementMode(true)
        plain.inputDigit("5")
        plain.inputTypedCurrencySymbol("€")
        XCTAssertFalse(plain.isMeasurementMode)
        XCTAssertEqual(plain.activeCurrencySymbol, "€")
        // A length, or a length result, ignores it: no error, nothing changes.
        let length = makeViewModel()
        length.setMeasurementMode(true)
        type("5'", into: length)
        length.inputTypedCurrencySymbol("$")
        XCTAssertTrue(length.isMeasurementMode)
        XCTAssertEqual(length.display, "5ft")
        type("+2'=", into: length)
        length.inputTypedCurrencySymbol("$")
        XCTAssertTrue(length.isMeasurementMode)
        XCTAssertEqual(length.display, "7.00ft")
    }

    func testAnotherCurrencyMidCalculationIsIgnored() {
        let dollars = makeViewModel()
        dollars.inputCurrencySymbol("$")
        dollars.inputDigit("2"); dollars.setOperator(.add); dollars.inputDigit("2")
        dollars.inputTypedCurrencySymbol("€")
        XCTAssertEqual(dollars.activeCurrencySymbol, "$")
        // On a single amount it still switches the currency.
        let single = makeViewModel()
        single.inputCurrencySymbol("$")
        single.inputDigit("2")
        single.inputTypedCurrencySymbol("€")
        XCTAssertEqual(single.activeCurrencySymbol, "€")
    }

    func testShorthandPastesWithOrWithoutSpaces() {
        for pasted in [#"5'3"+2'10""#, #"5' 3" + 2' 10""#, "5ft3in+2ft10in", "5 ft 3 in + 2 ft 10 in", "5′3″+2′10″"] {
            let viewModel = makeViewModel()
            viewModel.setMeasurementMode(true)
            XCTAssertTrue(viewModel.pasteMeasurement(pasted), pasted)
            viewModel.evaluate()
            // 8 ft 1 in, in feet.
            XCTAssertEqual(viewModel.display, "8.08ft", pasted)
        }
    }

    func testAUnitAgainstItsNumberIsDrawnSmall() {
        let text = DisplayRichText.attributed("8ft 1in", fontSize: 20, unitScale: 0.5)
        let styled = text.runs.filter { $0.font != nil }.map { String(text[$0.range].characters) }
        XCTAssertEqual(styled, ["ft", "in"])
        XCTAssertTrue(DisplayRichText.looksLikeMeasurement("8ft 1in"))
        XCTAssertFalse(DisplayRichText.looksLikeMeasurement("8 + 1"))
    }

    func testASquaredUnitIsDrawnSmallNotAsAFraction() {
        let text = DisplayRichText.attributed("77.44 m²", fontSize: 20, unitScale: 0.5)
        let styled = text.runs.filter { $0.font != nil }.map { String(text[$0.range].characters) }
        XCTAssertEqual(styled, ["m²"])
    }

    func testSelectingMeasureModeFromThePicker() {
        let viewModel = makeViewModel()
        CalculatorMode.measurement.select(on: viewModel, currencySymbol: "$")
        XCTAssertTrue(viewModel.isMeasurementMode)
        XCTAssertEqual(CalculatorMode.current(for: viewModel), .measurement)

        CalculatorMode.basic.select(on: viewModel, currencySymbol: "$")
        XCTAssertFalse(viewModel.isMeasurementMode)
        XCTAssertEqual(CalculatorMode.current(for: viewModel), .basic)
    }

    func testTheIssueExampleOnTheDisplay() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("1\"+55mm+1.4\"+0.8'+14 5/8=", into: viewModel)

        // 28.7904 in, rounded to 0.01 in, so the line ends in ≈.
        XCTAssertEqual(viewModel.display, "28.79in")
        XCTAssertEqual(viewModel.expressionDisplay, "1in + 55mm + 1.4in + 0.8ft + 14⁵⁄₈in ≈")
        XCTAssertEqual(viewModel.history.first?.displayResult, "28.79in")
        XCTAssertEqual(viewModel.history.first?.displayExpression, "1in + 55mm + 1.4in + 0.8ft + 14⁵⁄₈in ≈")
        XCTAssertEqual(viewModel.history.first?.expression, "1in + 55mm + 1.4in + 0.8ft + 14 5/8")
    }

    func testExactValuesShowNoTolerance() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("2in+6+3=", into: viewModel)
        XCTAssertEqual(viewModel.display, "11.00in")
        XCTAssertEqual(viewModel.expressionDisplay, "2in + 6in + 3in =")
    }

    func testAPlainNumberBesideTimesStaysACount() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("3*2'+4=", into: viewModel)
        XCTAssertEqual(viewModel.expressionDisplay, "3 × 2ft + 4ft =")
    }

    func testChangingTheResultUnitRerendersTheResult() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("1\"+55mm+1.4\"+0.8'+14 5/8=", into: viewModel)

        var settings = viewModel.measurementSettings
        settings.outputUnit = .unit(.millimetre)
        viewModel.setMeasurementSettings(settings)
        XCTAssertEqual(viewModel.display, "731.28mm")

        viewModel.setMeasurementSettings(settings)
        XCTAssertEqual(viewModel.display, "731.28mm")
    }

    func testTheDisplayShowsTheValueBeingTyped() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("5'3 1/2", into: viewModel)
        XCTAssertEqual(viewModel.display, "5ft 3¹⁄₂")
        viewModel.inputMeasurementUnit(.inch)
        XCTAssertEqual(viewModel.display, "5ft 3¹⁄₂in")
        viewModel.setOperator(.add)
        XCTAssertEqual(viewModel.expressionDisplay, "5ft 3¹⁄₂in +")
    }

    func testEnteringCarriesTheNumberInAndLeavingCarriesTheResultOut() {
        let viewModel = makeViewModel()
        viewModel.inputDigit("4")
        viewModel.inputDigit("2")
        viewModel.setMeasurementMode(true)
        XCTAssertEqual(viewModel.measurementCurrentEntry, "42")

        viewModel.inputMeasurementUnit(.centimetre)
        viewModel.evaluate()
        viewModel.setMeasurementMode(false)
        XCTAssertEqual(viewModel.currentValue, 42)
    }

    func testCurrencyAndMeasureAreSeparateModes() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        viewModel.inputCurrencySymbol("€")
        XCTAssertFalse(viewModel.isMeasurementMode)
        XCTAssertEqual(viewModel.activeCurrencySymbol, "€")

        viewModel.setMeasurementMode(true)
        XCTAssertNil(viewModel.activeCurrencySymbol)
    }

    func testUndoStepsBackThroughMeasureInput() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("12", into: viewModel)
        viewModel.inputMeasurementUnit(.foot)
        XCTAssertEqual(viewModel.display, "12ft")
        viewModel.undo()
        XCTAssertEqual(viewModel.display, "12")
        viewModel.undo()
        viewModel.undo()
        viewModel.undo()
        XCTAssertFalse(viewModel.isMeasurementMode)
    }

    func testPastAVolumeIsRefusedWithAMessage() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("2'*3'*4'*5'=", into: viewModel)
        XCTAssertTrue(viewModel.isErrorState)
        XCTAssertEqual(viewModel.display, localized("error.measure.units"))
    }

    func testRecallingAHistoryEntryWorksItOutAgain() throws {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("2'+6\"=", into: viewModel)
        let entry = try XCTUnwrap(viewModel.history.first)
        viewModel.clearAll()
        viewModel.setMeasurementMode(false)

        viewModel.reuse(entry)
        XCTAssertTrue(viewModel.isMeasurementMode)
        XCTAssertEqual(viewModel.display, entry.displayResult)
    }

    func testAllClearKeepsMeasureMode() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("3mm", into: viewModel)
        viewModel.clearAll()
        XCTAssertTrue(viewModel.isMeasurementMode)
        XCTAssertEqual(viewModel.display, "0")
    }

    func testEveryMeasureStringIsTranslated() {
        let keys = CalculatorMode.allCases.map(\.localizationKey)
            + MeasurementOutputUnit.allCases.map(\.nameKey)
            + ["function.measurement", "measure.unit.short", "measure.pane.title", "measure.reset",
               "measure.precision", "measure.fractions",
               MeasurementError.mismatchedUnits.messageKey, MeasurementError.divideByLength.messageKey,
               MeasurementError.mixesCurrency.messageKey]
        for language in ["Base", "en", "de", "es", "fr", "ja", "zh-Hans"] {
            guard let path = Bundle.module.path(forResource: language, ofType: "lproj"),
                  let bundle = Bundle(path: path) else {
                XCTFail("Missing \(language).lproj")
                continue
            }
            for key in keys {
                XCTAssertNotEqual(
                    bundle.localizedString(forKey: key, value: "__missing__", table: nil),
                    "__missing__",
                    "\(key) missing in \(language)"
                )
            }
        }
    }

    func testRoundingRoundsTheMeasuredResultAfterThePrecision() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("2'+5 1/4\"+30mm=", into: viewModel)
        XCTAssertEqual(viewModel.display, "2.54ft")

        viewModel.beginResultRounding()
        viewModel.setResultRoundingPrecision(1)
        viewModel.commitResultRoundingInteraction()
        XCTAssertEqual(viewModel.display, "2.5ft")
        XCTAssertTrue(viewModel.expressionDisplay.hasSuffix("≈"))
        XCTAssertEqual(viewModel.history.first?.displayResult, "2.5ft")

        // Each level drops one more digit, as in Basic, down to whole units.
        viewModel.setResultRoundingPrecision(2)
        XCTAssertEqual(viewModel.display, "3ft")
        viewModel.setResultRoundingPrecision(6)
        XCTAssertEqual(viewModel.display, "3ft")

        viewModel.removeResultRounding()
        XCTAssertEqual(viewModel.display, "2.54ft")
    }

    func testRoundingAFractionResultGoesToCoarserFractions() {
        let viewModel = makeViewModel()
        var settings = viewModel.measurementSettings
        settings.usesFractions = true
        viewModel.setMeasurementSettings(settings)
        viewModel.setMeasurementMode(true)
        type("5 13/16\"+1\"=", into: viewModel)
        XCTAssertEqual(MeasurementFractionText.plain(viewModel.display), "6 13/16in")

        viewModel.setResultRoundingPrecision(2)
        XCTAssertEqual(MeasurementFractionText.plain(viewModel.display), "6 3/4in")
        // Four levels from sixteenths is whole inches.
        viewModel.setResultRoundingPrecision(4)
        XCTAssertEqual(viewModel.display, "7in")

        // New input clears the rounding, as in Basic.
        type("+1\"=", into: viewModel)
        XCTAssertFalse(viewModel.isResultRoundingEnabled)
        XCTAssertEqual(MeasurementFractionText.plain(viewModel.display), "7 13/16in")
    }

    func testFractionsDefaultOnlyForTheUSNumberFormat() {
        XCTAssertTrue(MeasurementDisplaySettings.defaults(for: .western).usesFractions)
        for style in [NumberFormatStyle.european, .french, .indian, .swiss] {
            XCTAssertFalse(MeasurementDisplaySettings.defaults(for: style).usesFractions, "\(style)")
        }
        XCTAssertEqual(MeasurementDisplaySettings.defaults(for: .european).fractionDenominator(for: .inch), 16)
    }

    func testMeasureSettingsRoundTripAndKeepTheUsersFractionsChoice() {
        var settings = MeasurementDisplaySettings.defaults(for: .western)
        settings.outputUnit = .unit(.millimetre)
        settings.setPrecision(.decimals(3), for: .millimetre)
        settings.setPrecision(.fraction(32), for: .inch)
        let reloaded = MeasurementDisplaySettings(serialized: settings.serialized, numberStyle: .western)
        XCTAssertEqual(reloaded, settings)
        // Untouched, the Fractions switch follows the number format.
        XCTAssertFalse(MeasurementDisplaySettings(serialized: settings.serialized, numberStyle: .european).usesFractions)

        settings.usesFractions = false
        XCTAssertFalse(MeasurementDisplaySettings(serialized: settings.serialized, numberStyle: .western).usesFractions)
    }

    func testEachPageRemembersItsMeasureSettings() {
        var stored = CalculatorScreenSettings(themeRawValue: "system", languageCode: "en", usesScientificNotation: true, numberFormatStyleRawValue: "western")
        var settings = MeasurementDisplaySettings.defaults(for: .western)
        settings.outputUnit = .unit(.centimetre)
        stored.measurementSettings = settings.serialized
        let screen = CalculatorScreenSession(settings: stored)
        XCTAssertEqual(screen.viewModel.measurementSettings.outputUnit, .unit(.centimetre))
        XCTAssertTrue(screen.viewModel.measurementSettings.usesFractions)

        let other = CalculatorScreenSession(settings: CalculatorScreenSettings(themeRawValue: "system", languageCode: "en", usesScientificNotation: true, numberFormatStyleRawValue: "european"))
        XCTAssertNil(other.viewModel.measurementSettings.outputUnit)
        XCTAssertFalse(other.viewModel.measurementSettings.usesFractions)
    }

    // MARK: Review fixes

    func testADigitAfterInchesOrMillimetresIsIgnored() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("5\"3", into: viewModel)
        XCTAssertEqual(viewModel.display, "5in")
        type("+2\"=", into: viewModel)
        XCTAssertEqual(viewModel.display, "7.00in")

        viewModel.clearAll()
        type("5'3", into: viewModel)
        XCTAssertEqual(viewModel.display, "5ft 3", "feet still take inches after them")
    }

    func testSignOnAResultClearsItsOperationLine() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("5'+2'=", into: viewModel)
        viewModel.toggleSign()
        XCTAssertEqual(viewModel.display, "-7.00ft")
        XCTAssertEqual(viewModel.expressionDisplay, "")
    }

    func testATypedUnitIsOneUndoStep() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("5inch", into: viewModel)
        XCTAssertEqual(viewModel.display, "5in")
        viewModel.undo()
        XCTAssertEqual(viewModel.display, "5")
    }

    func testAKeyThatChangesNothingKeepsRounding() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("10m:3=", into: viewModel)
        viewModel.beginResultRounding()
        viewModel.setResultRoundingPrecision(1)
        viewModel.commitResultRoundingInteraction()
        XCTAssertEqual(viewModel.display, "3.3m")
        XCTAssertTrue(viewModel.handleMeasurementKey(" "))
        XCTAssertFalse(viewModel.handleMeasurementKey("q"))
        XCTAssertEqual(viewModel.display, "3.3m")
        XCTAssertTrue(viewModel.isResultRoundingEnabled)
        viewModel.undo()
        XCTAssertEqual(viewModel.display, "3.33m", "the space and the q were not undo steps")
    }

    func testALetterThatIsNoUnitKeepsTheDecimalPoint() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("5.", into: viewModel)
        XCTAssertFalse(viewModel.handleMeasurementKey("q"))
        XCTAssertEqual(viewModel.display, "5.")
    }

    func testTheRoundedFigureCarriesIntoMeasure() {
        let viewModel = makeViewModel()
        type("100:3=", into: viewModel)
        viewModel.beginResultRounding()
        viewModel.setResultRoundingPrecision(12)
        viewModel.commitResultRoundingInteraction()
        XCTAssertEqual(viewModel.display, "33.33")
        XCTAssertTrue(viewModel.handleMeasurementKey("'"))
        XCTAssertEqual(viewModel.display, "33.33ft")
    }

    func testACarriedValueFitsTheDigitLimit() {
        let viewModel = makeViewModel()
        type("100:3=", into: viewModel)
        XCTAssertTrue(viewModel.handleMeasurementKey("'"))
        XCTAssertEqual(viewModel.display, "33.3333333333333ft")
    }

    func testTheSwissApostropheStillGroupsDigits() {
        let viewModel = CalculatorViewModel(numberFormatStyle: .swiss)
        viewModel.inputDigit("1")
        XCTAssertFalse(viewModel.handleMeasurementKey("'"))
        XCTAssertFalse(viewModel.isMeasurementMode)
        XCTAssertTrue(viewModel.handleMeasurementKey("\""), "inches still switch")
        XCTAssertTrue(viewModel.isMeasurementMode)
    }

    func testAFractionThatRoundsToNothingHasNoSign() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementSettings(MeasurementDisplaySettings(fractionsPreference: true))
        viewModel.setMeasurementMode(true)
        type("1/64\"-1/32\"=", into: viewModel)
        XCTAssertEqual(viewModel.display, "0in")
    }
}

// Local unit words when pasting, and primes for feet and inches.
final class MeasurementLocalUnitTests: XCTestCase {
    private let spanish = "pulg=in, pulgada=in, pulgadas=in, pie=ft, pies=ft, metros=m"

    func testPastingSpanishUnitWords() {
        XCTAssertEqual(LengthUnit.englishSpellings(in: "5 pies 3 pulg. + 2 metros", localSpellings: spanish), "5 ft 3 in + 2 m")
        let items = MeasurementPaste.items(from: "5 pies 3 pulg.", numberStyle: .western, localSpellings: spanish)
        XCTAssertNotNil(items)
        XCTAssertEqual(items, MeasurementPaste.items(from: "5ft 3in", numberStyle: .western, localSpellings: ""))
    }

    func testLocalWordsAreReadOnlyInTheirLanguage() {
        // English has no local words, so "pies" is not a unit.
        XCTAssertNil(MeasurementPaste.items(from: "5 pies", numberStyle: .western, localSpellings: ""))
    }

    func testPastingJapaneseAndChineseUnitWords() {
        XCTAssertEqual(LengthUnit.englishSpellings(in: "5フィート3インチ", localSpellings: "インチ=in, フィート=ft"), "5ft3in")
        XCTAssertEqual(LengthUnit.englishSpellings(in: "5英尺3英寸", localSpellings: "英寸=in, 英尺=ft"), "5ft3in")
    }

    func testFeetAndInchesDrawAsPrimesWhereTheLanguageSaysSo() {
        let primes: (String) -> String = { ["measure.symbol.foot": "′", "measure.symbol.inch": "″"][$0] ?? $0 }
        XCTAssertEqual(LengthUnit.foot.displaySymbol(localize: primes), "′")
        XCTAssertEqual(LengthUnit.inch.displaySymbol(localize: primes), "″")
        XCTAssertEqual(LengthUnit.foot.displaySymbol(power: 2, localize: primes), "ft")
        XCTAssertEqual(LengthUnit.metre.displaySymbol(localize: primes), "m")
        XCTAssertEqual(LengthUnit.foot.displaySymbol(localize: { _ in "ft" }), "ft")
    }

    func testUnitKeysUseTheLanguagesOwnLabels() {
        let spanish: (String) -> String = { ["measure.key.inch": "pulg", "measure.key.foot": "pie"][$0] ?? $0 }
        XCTAssertEqual(LengthUnit.inch.keyLabel(localize: spanish), "pulg")
        XCTAssertEqual(LengthUnit.foot.keyLabel(localize: spanish), "pie")
        XCTAssertEqual(LengthUnit.millimetre.keyLabel(localize: spanish), "mm")
        // A missing label falls back to the symbol.
        XCTAssertEqual(LengthUnit.yard.keyLabel(localize: spanish), "yd")
    }

    func testEveryLanguageHasTheSymbolStrings() throws {
        for (language, foot) in [("en", "ft"), ("de", "′"), ("es", "′"), ("fr", "′"), ("ja", "′"), ("zh-Hans", "′")] {
            let path = try XCTUnwrap(Bundle.module.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            XCTAssertEqual(bundle.localizedString(forKey: "measure.symbol.foot", value: nil, table: "Localizable"), foot)
            for unit in ["inch", "foot", "yard", "mile"] {
                XCTAssertNotEqual(bundle.localizedString(forKey: "measure.key.\(unit)", value: nil, table: "Localizable"), "measure.key.\(unit)", language)
            }
            let spellings = bundle.localizedString(forKey: "measure.paste.spellings", value: nil, table: "Localizable")
            XCTAssertNotEqual(spellings, "measure.paste.spellings", language)
            // Every pair names a unit the parser knows.
            for pair in spellings.split(separator: ",") {
                let symbol = pair.split(separator: "=").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                XCTAssertNotNil(LengthUnit.parse(symbol), "\(language): \(pair)")
            }
        }
    }
}

// Fixes from the review of #188.
final class MeasurementReviewTests: XCTestCase {
    private func makeViewModel() -> CalculatorViewModel {
        let viewModel = CalculatorViewModel()
        viewModel.measurementFallbackUnit = .inch
        return viewModel
    }

    private func type(_ text: String, into viewModel: CalculatorViewModel) {
        for character in text {
            switch character {
            case "0"..."9": viewModel.inputDigit(String(character))
            case ".": viewModel.inputDecimal()
            case " ": viewModel.inputMeasurementSpace()
            case "/": viewModel.inputMeasurementFractionBar()
            case "+": viewModel.setOperator(.add)
            case ":": viewModel.setOperator(.divide)
            case "=": viewModel.evaluate()
            case "'": viewModel.inputMeasurementUnit(.foot)
            case "\"": viewModel.inputMeasurementUnit(.inch)
            default: viewModel.inputMeasurementUnitLetter(character)
            }
        }
    }

    func testRecallingABasicRowLeavesMeasure() throws {
        let viewModel = makeViewModel()
        type("2+3=", into: viewModel)
        let basicRow = try XCTUnwrap(viewModel.history.first)
        viewModel.setMeasurementMode(true)
        type("4\"=", into: viewModel)
        viewModel.reuse(basicRow)
        XCTAssertFalse(viewModel.isMeasurementMode)
        XCTAssertEqual(viewModel.display, "5")
    }

    func testWholeInchesAreOneRoundingLevelAwayFromHalves() {
        let viewModel = makeViewModel()
        var settings = viewModel.measurementSettings
        settings.usesFractions = true
        viewModel.setMeasurementSettings(settings)
        viewModel.setMeasurementMode(true)
        type("6 3/8\"=", into: viewModel)
        viewModel.setResultRoundingPrecision(1)
        XCTAssertEqual(MeasurementFractionText.plain(viewModel.display), "6 3/8in")
        viewModel.setResultRoundingPrecision(4)
        XCTAssertEqual(viewModel.display, "6in")
    }

    func testRecallingARoundedRowKeepsTheRounding() throws {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("5.13m=", into: viewModel)
        viewModel.beginResultRounding()
        viewModel.setResultRoundingPrecision(1)
        viewModel.commitResultRoundingInteraction()
        XCTAssertEqual(viewModel.display, "5.1m")
        let roundedRow = try XCTUnwrap(viewModel.history.first)
        viewModel.clearAll()
        viewModel.reuse(roundedRow)
        XCTAssertEqual(viewModel.display, "5.1m")
    }

    func testRecallKeepsTheUnitACarriedResultGavePlainNumbers() throws {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("2'=", into: viewModel)
        type("+1=", into: viewModel)
        XCTAssertEqual(viewModel.display, "3.00ft")
        let row = try XCTUnwrap(viewModel.history.first)
        viewModel.clearAll()
        viewModel.reuse(row)
        XCTAssertEqual(viewModel.display, "3.00ft")
    }

    func testRecallingACalculationWithNoUnitStaysInMeasure() throws {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("2+3=", into: viewModel)
        let row = try XCTUnwrap(viewModel.history.first)
        viewModel.setMeasurementMode(false)
        viewModel.clearAll()
        viewModel.reuse(row)
        XCTAssertTrue(viewModel.isMeasurementMode)
        XCTAssertEqual(viewModel.display, "5.00in")
    }

    func testAValueThatCannotBeReadIsAnError() {
        let viewModel = makeViewModel()
        viewModel.setMeasurementMode(true)
        type("5\"+1/0=", into: viewModel)
        XCTAssertEqual(viewModel.display, localized("error.invalidInput"))
    }

    private func pasted(_ text: String, numberStyle: NumberFormatStyle = .western) -> String? {
        guard let items = MeasurementPaste.items(from: text, numberStyle: numberStyle, localSpellings: "") else { return nil }
        var entry = MeasurementEntry()
        entry.load(items)
        guard let result = entry.evaluate(fallbackUnit: .inch) else { return nil }
        let formatter = MeasurementFormatter(settings: MeasurementDisplaySettings(), numberStyle: numberStyle)
        return formatter.resultText(result.length, unit: .unit(result.firstUnit ?? .inch))
    }

    func testCopiedOperationsPasteBack() {
        XCTAssertNotNil(pasted("1in + 55mm ≈ 3.17in"), "a rounded operation ends in ≈")
        XCTAssertEqual(pasted("1/(4) × 10ft = 2.50ft"), "2.50ft")
        XCTAssertEqual(pasted("3² × 2ft"), "18.00ft")
        XCTAssertEqual(pasted("3m² ÷ 1m"), "3.00m", "a unit's exponent is still an area")
        XCTAssertEqual(pasted("1,23,456.00mm", numberStyle: .indian), "1,23,456.00mm")
    }
}

// Each unit keeps its own precision, starting from a default that suits it.
final class MeasurementUnitPrecisionTests: XCTestCase {
    func testUnitsStartAtHundredthsAndInchesAndFeetAtTheirFractions() {
        let settings = MeasurementDisplaySettings.default
        for unit in LengthUnit.allCases {
            XCTAssertEqual(settings.decimalPlaces(for: unit), 2, unit.rawValue)
        }
        XCTAssertEqual(settings.fractionDenominator(for: .inch), 16)
        XCTAssertEqual(settings.fractionDenominator(for: .foot), 4)
    }

    func testChangingOneUnitLeavesTheOthers() {
        var settings = MeasurementDisplaySettings.default
        settings.setPrecision(.decimals(0), for: .centimetre)
        XCTAssertEqual(settings.decimalPlaces(for: .centimetre), 0)
        XCTAssertEqual(settings.decimalPlaces(for: .mile), 2)
        XCTAssertEqual(settings.precision(for: .unit(.mile)), .decimals(2))
    }

    func testOnlyChangedUnitsAreStored() {
        var settings = MeasurementDisplaySettings.default
        XCTAssertEqual(settings.serialized, "")
        settings.setPrecision(.decimals(4), for: .kilometre)
        XCTAssertEqual(settings.serialized, "dp.kilometre=4")
        let reloaded = MeasurementDisplaySettings(serialized: settings.serialized, numberStyle: .european)
        XCTAssertEqual(reloaded.decimalPlaces(for: .kilometre), 4)
        XCTAssertEqual(reloaded.decimalPlaces(for: .metre), 2)
    }

    func testEachCalculatorKeepsItsOwnPrecision() {
        let first = CalculatorViewModel()
        let second = CalculatorViewModel()
        var settings = first.measurementSettings
        settings.setPrecision(.decimals(0), for: .centimetre)
        first.setMeasurementSettings(settings)
        XCTAssertEqual(first.measurementSettings.decimalPlaces(for: .centimetre), 0)
        XCTAssertEqual(second.measurementSettings.decimalPlaces(for: .centimetre), 2)
    }
}

final class MeasurementFootFractionTests: XCTestCase {
    func testFeetStartAtQuarterInchesAndInchesAtSixteenths() {
        var settings = MeasurementDisplaySettings.default
        settings.usesFractions = true
        let formatter = MeasurementFormatter(settings: settings, numberStyle: .western)
        let length = MeasuredLength(millimetres: Decimal(string: "742.95")! + Decimal(string: "1.5875")!) // 2 ft 5 5/16 in
        XCTAssertEqual(MeasurementFractionText.plain(formatter.resultText(length, unit: .unit(.foot))), "2ft 5 1/4in")
        XCTAssertEqual(MeasurementFractionText.plain(formatter.resultText(length, unit: .unit(.inch))), "29 5/16in")
    }
}
