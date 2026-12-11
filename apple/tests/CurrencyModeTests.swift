import XCTest
@testable import EnterCalcCore

/// Currency mode is derived state: the calculator is in it exactly when a
/// currency symbol is showing, so these cover entering and leaving it.
final class CurrencyModeTests: XCTestCase {
    private func enter(_ digits: String, into viewModel: CalculatorViewModel) {
        for character in digits {
            if character == "." {
                viewModel.inputDecimal()
            } else {
                viewModel.inputDigit(String(character))
            }
        }
    }

    func testTogglingOnEntersCurrencyMode() {
        let viewModel = CalculatorViewModel()
        enter("12", into: viewModel)

        viewModel.toggleCurrencySymbol("£")

        XCTAssertEqual(viewModel.activeCurrencySymbol, "£")
        XCTAssertTrue(viewModel.display.contains("£"))
    }

    func testTogglingOffLeavesCurrencyModeAndDropsTheSymbol() {
        let viewModel = CalculatorViewModel()
        enter("12", into: viewModel)
        viewModel.toggleCurrencySymbol("£")

        viewModel.toggleCurrencySymbol("£")

        XCTAssertNil(viewModel.activeCurrencySymbol)
        XCTAssertFalse(viewModel.display.contains("£"))
    }

    // The entered number is a separate concern from how it is labelled, so
    // leaving currency mode must not disturb it.
    func testTogglingOffPreservesTheEnteredValue() {
        let viewModel = CalculatorViewModel()
        enter("12.50", into: viewModel)
        viewModel.toggleCurrencySymbol("$")

        viewModel.toggleCurrencySymbol("$")

        XCTAssertEqual(viewModel.display, "12.5")
    }

    // The key is the way out of currency mode however it was entered — including
    // a symbol typed on a hardware keyboard that differs from the configured one.
    func testTogglingClearsASymbolThatDiffersFromTheConfiguredOne() {
        let viewModel = CalculatorViewModel()
        enter("5", into: viewModel)
        viewModel.inputCurrencySymbol("€")

        viewModel.toggleCurrencySymbol("$")

        XCTAssertNil(viewModel.activeCurrencySymbol)
    }

    func testClearingWithoutAnActiveSymbolIsANoOp() {
        let viewModel = CalculatorViewModel()
        enter("7", into: viewModel)

        viewModel.clearCurrencySymbol()

        XCTAssertNil(viewModel.activeCurrencySymbol)
        XCTAssertEqual(viewModel.display, "7")
    }

    func testTogglingCurrencyIsUndoable() {
        let viewModel = CalculatorViewModel()
        enter("40", into: viewModel)
        viewModel.toggleCurrencySymbol("$")
        XCTAssertEqual(viewModel.activeCurrencySymbol, "$")

        viewModel.toggleCurrencySymbol("$")
        XCTAssertNil(viewModel.activeCurrencySymbol)

        viewModel.undo()

        XCTAssertEqual(viewModel.activeCurrencySymbol, "$")
    }

    // Currency mode is a mode the user switched on, not part of the calculation,
    // so clearing the entry must not silently drop it.
    func testCurrencyModeSurvivesAllClear() {
        let viewModel = CalculatorViewModel()
        enter("40", into: viewModel)
        viewModel.toggleCurrencySymbol("$")

        viewModel.clearAll()

        XCTAssertEqual(viewModel.activeCurrencySymbol, "$")
        enter("7", into: viewModel)
        XCTAssertTrue(viewModel.display.contains("$"), "expected currency in \(viewModel.display)")
    }

    // The key stays the only way out, so it must still work after a clear.
    func testCurrencyModeCanBeTurnedOffAfterAllClear() {
        let viewModel = CalculatorViewModel()
        enter("40", into: viewModel)
        viewModel.toggleCurrencySymbol("$")
        viewModel.clearAll()

        viewModel.toggleCurrencySymbol("$")

        XCTAssertNil(viewModel.activeCurrencySymbol)
    }

    func testCurrencyModeSurvivesArithmetic() {
        let viewModel = CalculatorViewModel()
        enter("10", into: viewModel)
        viewModel.toggleCurrencySymbol("$")
        viewModel.setOperator(.add)
        enter("5", into: viewModel)
        viewModel.evaluate()

        XCTAssertEqual(viewModel.activeCurrencySymbol, "$")
        XCTAssertTrue(viewModel.display.contains("$"), "expected currency in \(viewModel.display)")
    }

    // MARK: - The symbol is visible whenever currency mode is on

    // Pressing the currency key with nothing entered has to show "$0", not a
    // bare "0" — otherwise the only sign the mode is on is the label, and the
    // key looks like it did nothing.
    func testCurrencyOnAnUntouchedZeroShowsTheSymbol() {
        let viewModel = CalculatorViewModel()
        viewModel.toggleCurrencySymbol("$")

        XCTAssertEqual(viewModel.display, "$0")
    }

    func testCurrencyOnATypedZeroShowsTheSymbol() {
        let viewModel = CalculatorViewModel()
        enter("0", into: viewModel)
        viewModel.toggleCurrencySymbol("$")

        XCTAssertEqual(viewModel.display, "$0")
    }

    // All Clear keeps currency mode on, so the zero it leaves behind has to
    // keep the symbol too.
    func testAllClearLeavesTheSymbolOnTheZero() {
        let viewModel = CalculatorViewModel()
        viewModel.toggleCurrencySymbol("$")
        enter("12", into: viewModel)
        viewModel.clearAll()

        XCTAssertEqual(viewModel.activeCurrencySymbol, "$")
        XCTAssertEqual(viewModel.display, "$0")
    }

    // Sweeps the states a value can be in and asserts the symbol is on screen
    // in every one of them. Percent is excluded deliberately: the result is a
    // ratio rather than an amount, so it drops the symbol on purpose.
    func testSymbolStaysVisibleAcrossValueStates() {
        let cases: [(String, (CalculatorViewModel) -> Void)] = [
            ("nothing entered", { _ in }),
            ("typed zero", { $0.inputDigit("0") }),
            ("typed value", { $0.inputDigit("1"); $0.inputDigit("2") }),
            ("after all clear", { $0.inputDigit("1"); $0.clearAll() }),
            ("pending operator", { $0.inputDigit("5"); $0.setOperator(.add) }),
            ("after evaluate", { vm in
                vm.inputDigit("1"); vm.setOperator(.add); vm.inputDigit("2"); vm.evaluate()
            }),
            ("after backspace to empty", { $0.inputDigit("7"); $0.backspace() }),
            ("after sign toggle", { $0.inputDigit("5"); $0.toggleSign() }),
            ("after square", { $0.inputDigit("3"); $0.square() }),
            ("after undo", { $0.inputDigit("9"); $0.undo() })
        ]

        for (name, steps) in cases {
            let viewModel = CalculatorViewModel()
            viewModel.toggleCurrencySymbol("$")
            steps(viewModel)

            XCTAssertEqual(viewModel.activeCurrencySymbol, "$", "currency mode lost: \(name)")
            XCTAssertTrue(
                viewModel.display.contains("$"),
                "expected the symbol in \(name), got \(viewModel.display)"
            )
        }
    }

    // The configured symbol is whatever the user picked, so the check above
    // must not be quietly specific to the dollar sign.
    func testSymbolStaysVisibleForOtherCurrencies() {
        for symbol in ["€", "£", "¥", "₹"] {
            let viewModel = CalculatorViewModel()
            viewModel.toggleCurrencySymbol(symbol)

            XCTAssertEqual(viewModel.display, "\(symbol)0", "wrong display for \(symbol)")
        }
    }

    // MARK: - Editing caret (#118)

    /// The display with a `|` where the caret is drawn, so a failure reads as
    /// the misplacement itself.
    private func caretRendering(of viewModel: CalculatorViewModel) -> String {
        let characters = Array(viewModel.display)
        guard let boundary = viewModel.displayEditCaretBoundaryIndex else { return viewModel.display }
        return String(characters[..<boundary]) + "|" + String(characters[boundary...])
    }

    private func currencyViewModel(_ digits: String, symbol: String, negative: Bool = false, style: NumberFormatStyle? = nil) -> CalculatorViewModel {
        let viewModel = CalculatorViewModel()
        if let style { viewModel.setNumberFormatStyle(style) }
        enter(digits, into: viewModel)
        if negative { viewModel.toggleSign() }
        viewModel.toggleCurrencySymbol(symbol)
        return viewModel
    }

    // Tapping at the very start of the display must put the caret after the
    // symbol, before the first digit: the symbol is not something you edit.
    func testTappingTheStartOfTheDisplayPutsTheCaretAfterTheSymbol() {
        let dollars = currencyViewModel("120", symbol: "$")
        dollars.setDisplayEditCursor(displayBoundaryIndex: 0)
        XCTAssertEqual(caretRendering(of: dollars), "$|120")

        let euros = currencyViewModel("1234", symbol: "€", style: .western)
        euros.setDisplayEditCursor(displayBoundaryIndex: 0)
        XCTAssertEqual(caretRendering(of: euros), "€|1,234")
    }

    // Symbols accepted from a hardware keyboard go beyond the Settings
    // picker's catalog, and must be stepped over just the same.
    func testSymbolsOutsideTheCatalogAlsoKeepTheCaretAfterThem() {
        for symbol in ["₿", "₤"] {
            XCTAssertNil(CurrencyCatalog.option(forSymbol: symbol), "\(symbol) is in the catalog now; pick another")
            let viewModel = currencyViewModel("120", symbol: symbol)
            viewModel.setDisplayEditCursor(displayBoundaryIndex: 0)
            XCTAssertEqual(caretRendering(of: viewModel), "\(symbol)|120")
        }
    }

    func testTappingJustAfterTheSymbolPutsTheCaretAfterIt() {
        let viewModel = currencyViewModel("120", symbol: "£")
        viewModel.setDisplayEditCursor(displayBoundaryIndex: 1)
        XCTAssertEqual(caretRendering(of: viewModel), "£|120")
    }

    func testMovingLeftStopsAfterTheSymbol() {
        let viewModel = currencyViewModel("120", symbol: "$")
        viewModel.setDisplayEditCursor(displayBoundaryIndex: Array(viewModel.display).count)
        for _ in 0..<6 { viewModel.moveDisplayEditCursorLeft() }
        XCTAssertEqual(caretRendering(of: viewModel), "$|120")
    }

    func testNegativeAmountPutsTheCaretAfterTheSignAndSymbol() {
        let viewModel = currencyViewModel("120", symbol: "$", negative: true)
        viewModel.setDisplayEditCursor(displayBoundaryIndex: 0)
        XCTAssertEqual(caretRendering(of: viewModel), "-$|120")
    }

    // Grouping separators are still skipped the other way: the caret sits
    // right after the digit it follows, not after the separator.
    func testCaretStillStopsBeforeAGroupingSeparator() {
        let viewModel = currencyViewModel("1234", symbol: "$", style: .western)
        viewModel.setDisplayEditCursor(displayBoundaryIndex: 2)
        XCTAssertEqual(caretRendering(of: viewModel), "$1|,234")
    }

    // A digit typed at the leftmost caret position goes in front of the
    // first digit, behind the symbol.
    func testTypingAtTheLeftmostCaretInsertsAfterTheSymbol() {
        let viewModel = currencyViewModel("120", symbol: "$")
        viewModel.setDisplayEditCursor(displayBoundaryIndex: 0)
        viewModel.inputDigit("5")
        XCTAssertEqual(viewModel.display, "$5,120")
        XCTAssertEqual(caretRendering(of: viewModel), "$5|,120")
    }

    // MARK: - Live VAT and Tip (#124)

    // Opening a panel writes its result straight away; changing the rate
    // replaces it rather than stacking, and one undo returns to the amount the
    // panel started from.
    func testLiveToolResultReplacesItselfAndUndoesInOneStep() {
        let viewModel = currencyViewModel("100", symbol: "€")
        let base = viewModel.toolBase(for: .vat)
        XCTAssertEqual(base, 100)

        viewModel.applyLiveToolResult(119, tool: .vat, base: base, describedBy: "Add VAT 19% =")
        XCTAssertEqual(viewModel.currentValue, 119)
        XCTAssertEqual(viewModel.toolBase(for: .vat), 100, "reopening works from the original amount")

        viewModel.applyLiveToolResult(107, tool: .vat, base: base, describedBy: "Add VAT 7% =")
        XCTAssertEqual(viewModel.currentValue, 107)

        viewModel.undo()
        XCTAssertEqual(viewModel.currentValue, 100, "one undo step for the whole adjustment")
    }

    // Another tool, or anything typed after the result, starts from what is
    // on the display.
    func testToolBaseFollowsTheDisplayOnceSomethingElseHappens() {
        let viewModel = currencyViewModel("100", symbol: "€")
        viewModel.applyLiveToolResult(119, tool: .vat, base: 100, describedBy: "Add VAT 19% =")

        XCTAssertEqual(viewModel.toolBase(for: .tip), 119, "tipping on a VAT-inclusive price")

        viewModel.inputDigit("5")
        XCTAssertEqual(viewModel.toolBase(for: .vat), viewModel.currentValue)
        XCTAssertEqual(viewModel.currentValue, 5)
    }

    // The trash button restores the display exactly as it was before the
    // panel opened, and does nothing for a tool that isn't on the display.
    func testRemovingALiveToolResultRestoresTheOriginal() {
        let viewModel = currencyViewModel("100", symbol: "€")
        viewModel.applyLiveToolResult(119, tool: .vat, base: 100, describedBy: "Add VAT 19% =")
        viewModel.applyLiveToolResult(107, tool: .vat, base: 100, describedBy: "Add VAT 7% =")

        viewModel.removeLiveToolResult(.tip)
        XCTAssertEqual(viewModel.currentValue, 107, "Tip's trash leaves VAT alone")

        viewModel.removeLiveToolResult(.vat)
        XCTAssertEqual(viewModel.currentValue, 100)
        XCTAssertEqual(viewModel.toolBase(for: .vat), 100)
    }

    // VAT and Tip amounts show full cents, trailing zeros kept, in the active
    // number format, and none for the yen.
    func testCurrencyAmountsShowTheCurrencysFullDecimals() {
        let pounds = currencyViewModel("1", symbol: "£")
        XCTAssertEqual(pounds.formattedCurrencyAmount(Decimal(string: "125.5")!, fractionDigits: 2), "£125.50")
        XCTAssertEqual(pounds.formattedCurrencyAmount(1234, fractionDigits: 2), "£1,234.00")
        XCTAssertEqual(pounds.formattedCurrencyAmount(Decimal(string: "0.005")!, fractionDigits: 2), "£0.01")

        let euros = currencyViewModel("1", symbol: "€", style: .european)
        XCTAssertEqual(euros.formattedCurrencyAmount(Decimal(string: "1234.5")!, fractionDigits: 2), "€1.234,50")

        let yen = currencyViewModel("1", symbol: "¥")
        XCTAssertEqual(yen.formattedCurrencyAmount(Decimal(string: "909.09")!, fractionDigits: 0), "¥909")
    }

    func testADivisionResultTurnsRoundingOnToTheCent() {
        let dollars = currencyViewModel("100", symbol: "$")
        dollars.setOperator(.divide)
        enter("3", into: dollars)
        dollars.evaluate()
        XCTAssertEqual(dollars.display, "$33.33")
        XCTAssertTrue(dollars.isResultRoundingEnabled, "the round key lights up")
        XCTAssertTrue(dollars.expressionDisplay.hasSuffix("≈"), dollars.expressionDisplay)
        XCTAssertEqual(dollars.history.first?.result, "$33.33")
    }

    func testTurningRoundingOffShowsEveryDigitAndStaysOff() {
        let dollars = currencyViewModel("100", symbol: "$")
        dollars.setOperator(.divide)
        enter("3", into: dollars)
        dollars.evaluate()
        dollars.removeResultRounding()
        XCTAssertFalse(dollars.isResultRoundingEnabled)
        XCTAssertTrue(dollars.display.hasPrefix("$33.3333"), dollars.display)
        // The next result is not rounded either.
        dollars.setOperator(.divide)
        enter("7", into: dollars)
        dollars.evaluate()
        XCTAssertFalse(dollars.isResultRoundingEnabled)
        // The AC button brings it back.
        dollars.clearEntry()
        enter("20", into: dollars)
        dollars.setOperator(.divide)
        enter("3", into: dollars)
        dollars.evaluate()
        XCTAssertEqual(dollars.display, "$6.67")
        XCTAssertTrue(dollars.isResultRoundingEnabled)
        dollars.removeResultRounding()
        // Entering currency mode again brings it back too.
        dollars.clearCurrencySymbol()
        dollars.toggleCurrencySymbol("$")
        dollars.clearAll()
        enter("10", into: dollars)
        dollars.setOperator(.divide)
        enter("3", into: dollars)
        dollars.evaluate()
        XCTAssertEqual(dollars.display, "$3.33")
    }

    func testCarryingOnFromARoundedResult() {
        let dollars = currencyViewModel("100", symbol: "$")
        dollars.setOperator(.divide)
        enter("3", into: dollars)
        dollars.evaluate()
        dollars.setOperator(.multiply)
        enter("3", into: dollars)
        dollars.evaluate()
        // The exact value carries on: $100, not $99.99.
        XCTAssertEqual(dollars.display, "$100")
        XCTAssertFalse(dollars.isResultRoundingEnabled)
    }

    func testTypingANewAmountAfterARoundedResult() {
        let dollars = currencyViewModel("100", symbol: "$")
        dollars.setOperator(.divide)
        enter("3", into: dollars)
        dollars.evaluate()
        enter("12.345", into: dollars)
        XCTAssertEqual(dollars.display, "$12.345")
        XCTAssertFalse(dollars.isResultRoundingEnabled)
    }

    func testAnExactResultLeavesRoundingOff() {
        let dollars = currencyViewModel("10", symbol: "$")
        dollars.setOperator(.divide)
        enter("4", into: dollars)
        dollars.evaluate()
        XCTAssertFalse(dollars.isResultRoundingEnabled)
        XCTAssertTrue(dollars.expressionDisplay.hasSuffix("="), dollars.expressionDisplay)
        XCTAssertEqual(dollars.display, "$2.50", "a result with cents shows both")
        XCTAssertEqual(dollars.history.first?.result, "$2.50")
    }

    func testCentsArePaddedOnlyForCurrenciesWithCents() {
        let euros = currencyViewModel("1.2", symbol: "€")
        euros.setOperator(.add)
        enter("1.2", into: euros)
        euros.evaluate()
        XCTAssertEqual(euros.display, "€2.40")
        let yen = currencyViewModel("5", symbol: "¥")
        yen.setOperator(.add)
        enter("5", into: yen)
        yen.evaluate()
        XCTAssertEqual(yen.display, "¥10", "yen has no cents to pad")
    }

    func testAutomaticRoundingTurnsOffForTheNextExactResult() {
        let dollars = currencyViewModel("100", symbol: "$")
        dollars.setOperator(.divide)
        enter("3", into: dollars)
        dollars.evaluate()
        dollars.clearAll()
        enter("5", into: dollars)
        dollars.setOperator(.add)
        enter("5", into: dollars)
        dollars.evaluate()
        XCTAssertFalse(dollars.isResultRoundingEnabled)
        XCTAssertEqual(dollars.display, "$10")
    }

    func testYenResultsAreRoundedWhole() {
        let yen = currencyViewModel("1000", symbol: "¥")
        yen.setOperator(.divide)
        enter("3", into: yen)
        yen.evaluate()
        XCTAssertEqual(yen.display, "¥333")
    }

    func testATypedAmountIsShownAsTyped() {
        let dollars = currencyViewModel("12.345", symbol: "$")
        XCTAssertEqual(dollars.display, "$12.345")
        XCTAssertFalse(dollars.isResultRoundingEnabled)
    }

    func testPlainNumbersAreNotRounded() {
        let viewModel = CalculatorViewModel()
        enter("100", into: viewModel)
        viewModel.setOperator(.divide)
        enter("3", into: viewModel)
        viewModel.evaluate()
        XCTAssertFalse(viewModel.isResultRoundingEnabled)
        XCTAssertEqual(viewModel.display, "33.33333333333333")
    }

    func testTipIsRoundedToTheCurrency() {
        XCTAssertEqual(TipBreakdown.roundedTip(bill: Decimal(string: "33.33")!, rate: 15, scale: 2), Decimal(string: "5"))
        XCTAssertEqual(TipBreakdown.roundedTip(bill: Decimal(string: "47.10")!, rate: 18, scale: 2), Decimal(string: "8.48"))
        XCTAssertEqual(TipBreakdown.roundedTip(bill: 1234, rate: 15, scale: 0), 185)
    }

    // The operation line starts from the amount the tool worked from.
    func testToolOperationLineShowsTheOriginalAmount() {
        let dollars = currencyViewModel("100", symbol: "$")
        XCTAssertEqual(dollars.toolOperationLine(base: 100, label: "VAT", rate: 10), "100 + VAT(10%) =")
        XCTAssertEqual(dollars.toolOperationLine(base: 110, label: "VAT", rate: 10, isRemoving: true), "110 − VAT(10%) =")
        XCTAssertEqual(dollars.toolOperationLine(base: 1234, label: "TIP", rate: Decimal(string: "17.5")!), "1,234 + TIP(17.5%) =")
    }

    // Moving the Tip slider to Off leaves the amount on its own: no operation
    // line, even one the amount had before the tip (here "50 + 50 =").
    func testTipOffClearsTheOperationLine() {
        let viewModel = currencyViewModel("50", symbol: "$")
        viewModel.setOperator(.add)
        enter("50", into: viewModel)
        viewModel.evaluate()
        XCTAssertFalse(viewModel.expressionDisplay.isEmpty)

        viewModel.applyLiveToolResult(118, tool: .tip, base: 100, describedBy: "100 + TIP(18%) =")
        viewModel.removeLiveToolResult(.tip, clearingOperationLine: true)

        XCTAssertEqual(viewModel.currentValue, 100)
        XCTAssertEqual(viewModel.expressionDisplay, "")
    }

    // The pane can open at 0% (Off), so no tip was applied: Off still clears
    // the operation line and leaves the amount alone.
    func testTipOffClearsTheOperationLineEvenWithoutATip() {
        let viewModel = currencyViewModel("50", symbol: "$")
        viewModel.setOperator(.add)
        enter("50", into: viewModel)
        viewModel.evaluate()

        viewModel.removeLiveToolResult(.tip, clearingOperationLine: true)

        XCTAssertEqual(viewModel.currentValue, 100)
        XCTAssertEqual(viewModel.expressionDisplay, "")
    }

    func testOperationLineRoundsTheRateForDisplayOnly() {
        let dollars = currencyViewModel("100", symbol: "$")
        XCTAssertEqual(dollars.toolOperationLine(base: 100, label: "VAT", rate: Decimal(string: "12.34567")!), "100 + VAT(12.346%) =")
    }

    // 10 + 5 typed but not entered: the panes press Enter first, so they work
    // from 15 and the calculation lands in history like any other.
    func testPendingCalculationIsDetectedAndEvaluatesIntoHistory() {
        let viewModel = currencyViewModel("10", symbol: "$")
        viewModel.setOperator(.add)
        enter("5", into: viewModel)
        XCTAssertTrue(viewModel.hasPendingCalculation)
        let historyCount = viewModel.history.count

        viewModel.evaluate()

        XCTAssertFalse(viewModel.hasPendingCalculation)
        XCTAssertEqual(viewModel.toolBase(for: .vat), 15)
        XCTAssertEqual(viewModel.history.count, historyCount + 1)
    }

    func testNothingPendingAfterAPlainNumber() {
        XCTAssertFalse(currencyViewModel("10", symbol: "$").hasPendingCalculation)
    }

    // Trash undoes the VAT; redo brings it back with its base, so reopening VAT
    // still works from 100 rather than compounding on 110 (review M1).
    func testRedoAfterTrashKeepsTheToolBase() {
        let viewModel = currencyViewModel("100", symbol: "$")
        viewModel.applyLiveToolResult(110, tool: .vat, base: 100, describedBy: "100 + VAT(10%) =")
        viewModel.removeLiveToolResult(.vat)
        XCTAssertEqual(viewModel.currentValue, 100)

        viewModel.redo()
        XCTAssertEqual(viewModel.currentValue, 110)
        XCTAssertEqual(viewModel.toolBase(for: .vat), 100)
    }

    // VAT, then Tip on the VAT-inclusive price, then Tip off: VAT's base comes
    // back with VAT's result (review M2).
    func testTipOffAfterVATRestoresTheVATBase() {
        let viewModel = currencyViewModel("100", symbol: "$")
        viewModel.applyLiveToolResult(110, tool: .vat, base: 100, describedBy: "100 + VAT(10%) =")
        let tipBase = viewModel.toolBase(for: .tip)
        XCTAssertEqual(tipBase, 110)
        viewModel.applyLiveToolResult(132, tool: .tip, base: tipBase, describedBy: "$110 + TIP(20%) =")

        viewModel.removeLiveToolResult(.tip)
        XCTAssertEqual(viewModel.currentValue, 110)
        XCTAssertEqual(viewModel.toolBase(for: .vat), 100)
    }

    // Clearing the operation line at Off is its own undo step.
    func testTipOffClearingTheLineCanBeUndone() {
        let viewModel = currencyViewModel("50", symbol: "$")
        viewModel.setOperator(.add)
        enter("50", into: viewModel)
        viewModel.evaluate()
        let line = viewModel.expressionDisplay

        viewModel.removeLiveToolResult(.tip, clearingOperationLine: true)
        XCTAssertEqual(viewModel.expressionDisplay, "")
        viewModel.undo()
        XCTAssertEqual(viewModel.expressionDisplay, line)
    }

    // Off is a new step, not an undo of the tip: Undo brings the tip back
    // (with its line and base) instead of leaving it on the redo stack.
    func testUndoAfterTipOffRestoresTheTip() {
        let viewModel = currencyViewModel("100", symbol: "$")
        viewModel.applyLiveToolResult(118, tool: .tip, base: 100, describedBy: "100 + TIP(18%) =")
        viewModel.removeLiveToolResult(.tip, clearingOperationLine: true)
        XCTAssertEqual(viewModel.currentValue, 100)
        XCTAssertEqual(viewModel.expressionDisplay, "")

        viewModel.undo()
        XCTAssertEqual(viewModel.currentValue, 118)
        XCTAssertEqual(viewModel.expressionDisplay, "100 + TIP(18%) =")
        XCTAssertEqual(viewModel.toolBase(for: .tip), 100)

        viewModel.redo()
        XCTAssertEqual(viewModel.currentValue, 100)
        XCTAssertEqual(viewModel.expressionDisplay, "")
    }

    // Changing the number format only reformats the display: reopening VAT
    // still replaces the VAT rather than adding it on top of the gross.
    func testNumberFormatChangeKeepsTheToolBase() {
        let viewModel = currencyViewModel("1234.5", symbol: "$")
        viewModel.applyLiveToolResult(Decimal(string: "1358.95")!, tool: .vat, base: Decimal(string: "1234.5")!, describedBy: "1,234.5 + VAT(10%) =")
        viewModel.setNumberFormatStyle(.european)
        XCTAssertEqual(viewModel.toolBase(for: .vat), Decimal(string: "1234.5"))

        viewModel.applyLiveToolResult(Decimal(string: "1481.4")!, tool: .vat, base: Decimal(string: "1234.5")!, describedBy: "1.234,5 + VAT(20%) =")
        viewModel.removeLiveToolResult(.vat)
        XCTAssertEqual(viewModel.currentValue, Decimal(string: "1234.5"))
    }

    // With the undo stack at its cap, a later change that leaves the display
    // alone (storing to memory) must not be mistaken for the VAT step: trash
    // writes the amount back instead of undoing the memory store.
    func testTrashWithAFullUndoStackRemovesTheVAT() {
        let viewModel = currencyViewModel("100", symbol: "$")
        for _ in 0..<120 { viewModel.storeMemory(); viewModel.clearMemory() }
        viewModel.applyLiveToolResult(110, tool: .vat, base: 100, describedBy: "100 + VAT(10%) =")
        viewModel.storeMemory()

        viewModel.removeLiveToolResult(.vat)
        XCTAssertEqual(viewModel.currentValue, 100)
        XCTAssertFalse(viewModel.memoryEntries.isEmpty)
    }

    // MARK: Review fixes

    func testUndoingRoundingOffKeepsRoundingAutomatic() {
        let viewModel = CalculatorViewModel()
        viewModel.inputCurrencySymbol("$")
        enter("100", into: viewModel)
        viewModel.setOperator(.divide)
        enter("3", into: viewModel)
        viewModel.evaluate()
        viewModel.beginResultRounding()
        viewModel.removeResultRounding()
        viewModel.commitResultRoundingInteraction()
        viewModel.undo()
        XCTAssertEqual(viewModel.display, "$33.33")

        enter("1", into: viewModel)
        viewModel.setOperator(.divide)
        enter("8", into: viewModel)
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "$0.13")
        enter("12345", into: viewModel)
        viewModel.setOperator(.divide)
        enter("7", into: viewModel)
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "$1,763.57")
    }

    func testSwitchingCurrencyRoundsToTheNewCurrency() {
        let viewModel = CalculatorViewModel()
        viewModel.inputCurrencySymbol("$")
        enter("100", into: viewModel)
        viewModel.setOperator(.divide)
        enter("3", into: viewModel)
        viewModel.evaluate()
        XCTAssertEqual(viewModel.display, "$33.33")
        viewModel.inputCurrencySymbol("¥")
        XCTAssertEqual(viewModel.display, "¥33")
        viewModel.inputCurrencySymbol("$")
        XCTAssertEqual(viewModel.display, "$33.33")
    }

    func testCubeRootIsWholeOnlyWhenExact() {
        XCTAssertEqual(CalculatorViewModel.cubeRoot(of: 27), 3)
        XCTAssertEqual(CalculatorViewModel.cubeRoot(of: -8), -2)
        XCTAssertNotEqual(CalculatorViewModel.cubeRoot(of: Decimal(string: "27.000000001")!), 3)
    }
}

// Fixes from the review of #188.
final class CurrencyRoundingReviewTests: XCTestCase {
    private func type(_ text: String, into viewModel: CalculatorViewModel) {
        for character in text {
            switch character {
            case ".": viewModel.inputDecimal()
            case ":": viewModel.setOperator(.divide)
            case "=": viewModel.evaluate()
            default: viewModel.inputDigit(String(character))
            }
        }
    }

    func testEqualsOnALoneAmountRoundsToCents() {
        let viewModel = CalculatorViewModel()
        viewModel.inputCurrencySymbol("$")
        type("12.345=", into: viewModel)
        XCTAssertEqual(viewModel.display, "$12.35")
    }

    func testEqualsAfterASquareRootRoundsToCents() {
        let viewModel = CalculatorViewModel()
        viewModel.inputCurrencySymbol("$")
        type("2", into: viewModel)
        viewModel.squareRoot()
        type("=", into: viewModel)
        XCTAssertEqual(viewModel.display, "$1.41")
    }

    func testAFractionOfACentRounds() {
        let half = CalculatorViewModel()
        half.inputCurrencySymbol("$")
        type("1:200=", into: half)
        XCTAssertEqual(half.display, "$0.01")

        // Recalling it rounds it again.
        let row = half.history.first!
        half.clearAll()
        half.reuse(row)
        XCTAssertEqual(half.display, "$0.01")

        let tenth = CalculatorViewModel()
        tenth.inputCurrencySymbol("$")
        type("1:1000=", into: tenth)
        XCTAssertEqual(tenth.display, "$0.00")
    }
}
