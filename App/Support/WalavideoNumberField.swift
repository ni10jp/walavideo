import AppKit
import SwiftUI

/// Standard AppKit editing keeps an unfinished expression out of the model.
struct WalavideoNumberField: NSViewRepresentable {
    private let title: String
    @Binding private var value: NSNumber?
    private let formatter: WalavideoNumberFormatter
    var isPlain = false
    var isLeading = false

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.locale) private var locale

    init(_ title: String, value: Binding<Double>, format: WalavideoNumberFormatStyle = .init(),
         isPlain: Bool = false, isLeading: Bool = false, suffix: String = "", requiresPositive: Bool = false,
         minimumExclusive: Double? = nil, maximumExclusive: Double? = nil) {
        self.title = title
        self.isPlain = isPlain
        self.isLeading = isLeading
        _value = Binding(
            get: { NSNumber(value: value.wrappedValue) },
            set: { if let number = $0 { value.wrappedValue = number.doubleValue } }
        )
        formatter = WalavideoNumberFormatter()
        formatter.number = format
        formatter.suffix = suffix
        formatter.requiresPositive = requiresPositive
        formatter.minimumExclusive = minimumExclusive
        formatter.maximumExclusive = maximumExclusive
    }

    init(_ title: String, value: Binding<Int>, format: WalavideoIntegerFormatStyle) {
        self.title = title
        _value = Binding(
            get: { NSNumber(value: value.wrappedValue) },
            set: { if let number = $0 { value.wrappedValue = number.intValue } }
        )
        formatter = WalavideoNumberFormatter()
        formatter.integer = format
    }

    init(_ title: String, value: Binding<Int?>, format: WalavideoIntegerFormatStyle) {
        self.title = title
        _value = Binding(
            get: { value.wrappedValue.map { NSNumber(value: $0) } },
            set: { value.wrappedValue = $0?.intValue }
        )
        formatter = WalavideoNumberFormatter()
        formatter.integer = format
        formatter.allowsEmpty = true
    }

    init(_ title: String, value: Binding<UInt>) {
        self.title = title
        _value = Binding(
            get: { NSNumber(value: value.wrappedValue) },
            set: { if let number = $0 { value.wrappedValue = number.uintValue } }
        )
        formatter = WalavideoNumberFormatter()
        formatter.unsignedInteger = .number.grouping(.never)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: "")
        field.bezelStyle = .roundedBezel
        field.borderShape = .automatic
        field.drawsBackground = false
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.delegate = context.coordinator
        updateNSView(field, context: context)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.value = $value
        if field.isEnabled != isEnabled { field.isEnabled = isEnabled }
        let alignment: NSTextAlignment = (layoutDirection == .rightToLeft) != isLeading ? .left : .right
        if field.alignment != alignment { field.alignment = alignment }
        if field.isBezeled != !isPlain { field.isBezeled = !isPlain }
        field.setAccessibilityLabel(title)
        // The native field editor owns text, selection and marked text while editing.
        guard field.currentEditor() == nil else { return }
        formatter.number = formatter.number.locale(locale)
        formatter.integer = formatter.integer?.locale(locale)
        formatter.unsignedInteger = formatter.unsignedInteger?.locale(locale)
        let current = field.formatter as? WalavideoNumberFormatter
        if current?.number != formatter.number || current?.integer != formatter.integer
            || current?.unsignedInteger != formatter.unsignedInteger
            || current?.suffix != formatter.suffix || current?.allowsEmpty != formatter.allowsEmpty
            || current?.requiresPositive != formatter.requiresPositive
            || current?.minimumExclusive != formatter.minimumExclusive
            || current?.maximumExclusive != formatter.maximumExclusive {
            field.formatter = formatter
        }
        let next = value
        if field.objectValue as? NSNumber != next || field.stringValue != (formatter.string(for: next) ?? "") {
            field.objectValue = next
        }
        context.coordinator.rememberDisplayedValue(next, formatter: formatter)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        guard let size = nsView.cell?.cellSize else { return nil }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? size.width
        return CGSize(width: width, height: size.height)
    }

    func makeCoordinator() -> Coordinator { Coordinator(value: $value) }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var value: Binding<NSNumber?>
        private var committedText: String?

        init(value: Binding<NSNumber?>) { self.value = value }

        func rememberDisplayedValue(_ value: NSNumber?, formatter: Formatter) {
            committedText = formatter.editingString(for: value as Any) ?? formatter.string(for: value)
        }

        func controlTextDidChange(_ notification: Notification) {
            committedText = nil
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let sender = notification.object as? NSTextField,
                  let editor = notification.userInfo?["NSFieldEditor"] as? NSText,
                  let formatter = sender.formatter else { return }
            let text = editor.string
            guard text != committedText else { return }
            let previous = value.wrappedValue
            // An unchanged formatted value must not round the stored number.
            if text == formatter.string(for: previous)
                || text == formatter.editingString(for: previous as Any) {
                committedText = text
                return
            }
            var parsed: AnyObject?
            guard formatter.getObjectValue(&parsed, for: text, errorDescription: nil) else { return }
            value.wrappedValue = parsed as? NSNumber
            committedText = text
        }
    }
}

/// Formatter leaves partial input unchanged; AppKit validates on editing completion.
final class WalavideoNumberFormatter: Formatter {
    var number = WalavideoNumberFormatStyle()
    var integer: WalavideoIntegerFormatStyle?
    var unsignedInteger: IntegerFormatStyle<UInt>?
    var allowsEmpty = false
    var requiresPositive = false
    var minimumExclusive: Double?
    var maximumExclusive: Double?
    var suffix = ""

    override func string(for object: Any?) -> String? {
        guard let value = object as? NSNumber, let text = editingString(for: value) else { return "" }
        guard !suffix.isEmpty else { return text }
        let unit = unitParts
        return unit.before + text + unit.after
    }

    private var locale: Locale { integer?.number.locale ?? number.number.locale }

    /// The text around a number for the unit, in the formatter's locale. Foundation places the units it
    /// formats itself (percent, degrees, hertz): before the number in Turkish percent, without a space for
    /// degrees. Other units follow the number after a space.
    private var unitParts: (before: String, after: String) {
        let sample = 50.0
        let formatted: String
        switch suffix {
        case "%":
            formatted = (sample / 100).formatted(.percent.locale(locale))
        case "°":
            formatted = Measurement(value: sample, unit: UnitAngle.degrees)
                .formatted(.measurement(width: .narrow, usage: .asProvided).locale(locale))
        case "Hz":
            formatted = Measurement(value: sample, unit: UnitFrequency.hertz)
                .formatted(.measurement(width: .abbreviated, usage: .asProvided).locale(locale))
        default:
            return ("", " " + suffix)
        }
        guard let range = formatted.range(of: sample.formatted(.number.locale(locale))) else { return ("", " " + suffix) }
        return (String(formatted[..<range.lowerBound]), String(formatted[range.upperBound...]))
    }

    override func editingString(for object: Any) -> String? {
        guard let value = object as? NSNumber else { return "" }
        if let unsignedInteger { return unsignedInteger.format(value.uintValue) }
        return integer.map { $0.format(value.intValue) } ?? number.format(value.doubleValue)
    }

    override func getObjectValue(
        _ object: AutoreleasingUnsafeMutablePointer<AnyObject?>?,
        for string: String,
        errorDescription error: AutoreleasingUnsafeMutablePointer<NSString?>?
    ) -> Bool {
        var input = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if !suffix.isEmpty {
            // The unit as this formatter shows it, or as typed on either side of the number.
            let unit = unitParts
            let marks = [unit.before, unit.after, suffix].map { $0.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)) }
            for mark in marks where !mark.isEmpty {
                if input.hasPrefix(mark) { input.removeFirst(mark.count) }
                if input.hasSuffix(mark) { input.removeLast(mark.count) }
                input = input.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
            }
        }
        if allowsEmpty, input.isEmpty {
            object?.pointee = nil
            return true
        }
        do {
            if unsignedInteger != nil {
                // Normalize decimal digits without converting the full integer through Double.
                var digits = ""
                for scalar in input.unicodeScalars {
                    guard scalar.properties.numericType == .decimal, let digit = scalar.properties.numericValue else {
                        throw CocoaError(.formatting)
                    }
                    digits.append(String(Int(digit)))
                }
                guard let value = UInt(digits) else { throw CocoaError(.formatting) }
                object?.pointee = NSNumber(value: value)
            } else if let integer {
                object?.pointee = NSNumber(value: try integer.parseStrategy.parse(input))
            } else {
                let value = try number.parseStrategy.parse(input)
                guard !requiresPositive || value > 0,
                      minimumExclusive.map({ value > $0 }) ?? true,
                      maximumExclusive.map({ value < $0 }) ?? true else { return false }
                object?.pointee = NSNumber(value: value)
            }
            return true
        } catch let failure {
            if unsignedInteger != nil { error?.pointee = failure.localizedDescription as NSString }
            return false
        }
    }
}
