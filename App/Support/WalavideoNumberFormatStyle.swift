import Foundation
import RegexBuilder

/// Number display and arithmetic parsing, shared by the native AppKit formatter.
struct WalavideoNumberFormatStyle: ParseableFormatStyle {
    var number: FloatingPointFormatStyle<Double> = .number

    func format(_ value: Double) -> String { number.format(value) }

    func locale(_ locale: Locale) -> Self {
        Self(number: number.locale(locale))
    }

    var parseStrategy: Strategy { Strategy(locale: number.locale) }

    struct Strategy: ParseStrategy {
        var locale: Locale

        func parse(_ input: String) throws -> Double {
            try WalavideoArithmetic.parse(input, locale: locale)
        }
    }
}

struct WalavideoIntegerFormatStyle: ParseableFormatStyle {
    var number: IntegerFormatStyle<Int> = .number

    func format(_ value: Int) -> String { number.format(value) }

    func locale(_ locale: Locale) -> Self {
        Self(number: number.locale(locale))
    }

    var parseStrategy: Strategy { Strategy(number: number) }

    struct Strategy: ParseStrategy {
        var number: IntegerFormatStyle<Int>

        func parse(_ input: String) throws -> Int {
            // Keep literal integers exact, including those beyond Double's precision.
            let literal = Regex { Capture { number } }
            if let match = input.trimmingCharacters(in: .whitespacesAndNewlines)
                .wholeMatch(of: literal) {
                return match.output.1
            }
            let result = try WalavideoArithmetic.parse(input, locale: number.locale)
            guard let value = Int(exactly: result.rounded()) else {
                throw CocoaError(.formatting)
            }
            return value
        }
    }
}

private enum WalavideoArithmetic {
    private enum Operation: Character {
        case add = "+", subtract = "-", multiply = "*", divide = "/"
        case parenthesis = "(", negate = "~"

        var precedence: Int {
            switch self {
            case .parenthesis: 0
            case .add, .subtract: 1
            case .multiply, .divide: 2
            case .negate: 3
            }
        }

        func apply(to values: inout [Double]) throws {
            guard self != .parenthesis, let right = values.popLast() else {
                throw CocoaError(.formatting)
            }
            if self == .negate {
                values.append(-right)
                return
            }
            guard let left = values.popLast() else { throw CocoaError(.formatting) }
            switch self {
            case .add: values.append(left + right)
            case .subtract: values.append(left - right)
            case .multiply: values.append(left * right)
            case .divide: values.append(left / right)
            case .parenthesis, .negate: throw CocoaError(.formatting)
            }
        }
    }

    static func parse(_ input: String, locale: Locale) throws -> Double {
        let number = Regex { Capture { FloatingPointFormatStyle<Double>(locale: locale) } }
        // Where a full stop is neither the decimal nor the grouping separator (French, Russian, Swedish...),
        // a typed "1.5" means the decimal it reads as everywhere else.
        var input = input
        if let decimal = locale.decimalSeparator, decimal != ".", locale.groupingSeparator != "." {
            input = input.replacingOccurrences(of: ".", with: decimal)
        }
        var index = input.startIndex
        var values: [Double] = []
        var operations: [Operation] = []
        var expectsValue = true

        // Stacks keep nested parentheses from consuming the call stack.
        while index < input.endIndex {
            let character = input[index]
            if character.isWhitespace {
                input.formIndex(after: &index)
                continue
            }
            if expectsValue {
                switch character {
                case "+": break
                case "-": operations.append(.negate)
                case "(": operations.append(.parenthesis)
                default:
                    guard let match = input[index...].prefixMatch(of: number) else {
                        throw CocoaError(.formatting)
                    }
                    values.append(match.output.1)
                    index = match.range.upperBound
                    expectsValue = false
                    continue
                }
            } else if character == ")" {
                while let operation = operations.last, operation != .parenthesis {
                    operations.removeLast()
                    try operation.apply(to: &values)
                }
                guard operations.popLast() == .parenthesis else {
                    throw CocoaError(.formatting)
                }
            } else {
                guard let operation = Operation(rawValue: character),
                      operation != .parenthesis, operation != .negate else {
                    throw CocoaError(.formatting)
                }
                while let previous = operations.last,
                      previous.precedence >= operation.precedence {
                    operations.removeLast()
                    try previous.apply(to: &values)
                }
                operations.append(operation)
                expectsValue = true
            }
            input.formIndex(after: &index)
        }
        guard !expectsValue else { throw CocoaError(.formatting) }
        while let operation = operations.popLast() {
            try operation.apply(to: &values)
        }
        guard values.count == 1, let result = values.first, result.isFinite else {
            throw CocoaError(.formatting)
        }
        return result
    }
}
