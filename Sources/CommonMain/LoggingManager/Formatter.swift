//
//  Formatter.swift
//  GrowthBookTests
//
//  Created by Volodymyr Nazarkevych on 26.04.2022.
//

import Foundation

public enum Component: Sendable {
    case date(String)
    case message
    case level
    case file(fullPath: Bool, fileExtension: Bool)
    case line
    case column
    case function
    case location
    /// Runs on the thread that logs the message, so it may run on several threads at once.
    case block(@Sendable () -> Any?)
}

open class Formatters: @unchecked Sendable {}

open class Formatter: Formatters, @unchecked Sendable {
    /// The formatter format.
    private let format: String

    /// The formatter components.
    private let components: [Component]

    /// The date formatter. Its format is set again for every date, and messages are formatted on the
    /// thread that logs them, so it is used only under `dateFormatterLock`.
    private let dateFormatter = DateFormatter()
    private let dateFormatterLock = NSLock()

    private let loggerLock = NSLock()
    private weak var _logger: GBLogger?

    /// The logger this formatter reads its theme from.
    ///
    /// `Formatter.default` is a shared instance, so this reference is reassigned whenever another
    /// logger adopts the formatter — while formatting may be reading it from a different thread.
    /// The storage stays `weak` to avoid a retain cycle with the logger; the accessors make the
    /// hand-off atomic, which is what `@unchecked Sendable` on this class promises.
    var logger: GBLogger? {
        get { loggerLock.lock(); defer { loggerLock.unlock() }; return _logger }
        set { loggerLock.lock(); defer { loggerLock.unlock() }; _logger = newValue }
    }

    /// The formatter textual representation.
    var description: String {
        return String(format: format, arguments: components.map { (component: Component) -> CVarArg in
            return String(describing: component).uppercased()
        })
    }

    /**
     Creates and returns a new formatter with the specified format and components.

     - parameter format:     The formatter format.
     - parameter components: The formatter components.

     - returns: A newly created formatter.
     */
    public convenience init(_ format: String, _ components: Component...) {
        self.init(format, components)
    }

    /**
     Creates and returns a new formatter with the specified format and components.

     - parameter format:     The formatter format.
     - parameter components: The formatter components.

     - returns: A newly created formatter.
     */
    public init(_ format: String, _ components: [Component]) {
        self.format = format
        self.components = components
    }

    /**
     Formats a string with the formatter format and components.

     - parameter level:      The severity level.
     - parameter items:      The items to format.
     - parameter separator:  The separator between the items.
     - parameter terminator: The terminator of the formatted string.
     - parameter file:       The log file path.
     - parameter line:       The log line number.
     - parameter column:     The log column number.
     - parameter function:   The log function.
     - parameter date:       The log date.

     - returns: A formatted string.
     */
    func format(level: Level, items: [Any], separator: String, terminator: String, file: String, line: Int, column: Int, function: String, date: Date) -> String {
        let arguments = components.map { (component: Component) -> CVarArg in
            switch component {
            case let .date(dateFormat):
                return format(date: date, dateFormat: dateFormat)
            case let .file(fullPath, fileExtension):
                return format(file: file, fullPath: fullPath, fileExtension: fileExtension)
            case .function:
                return String(function)
            case .line:
                return String(line)
            case .column:
                return String(column)
            case .level:
                return format(level: level)
            case .message:
                return items.map({ String(describing: $0) }).joined(separator: separator)
            case .location:
                return format(file: file, line: line)
            case let .block(block):
                return block().flatMap({ String(describing: $0) }) ?? ""
            }
        }

        return String(format: format, arguments: arguments) + terminator
    }

    /**
     Formats a string with the formatter format and components.

     - parameter description:               The measure description.
     - parameter average:                   The average time.
     - parameter relativeStandardDeviation: The relative standard description.
     - parameter file:                      The log file path.
     - parameter line:                      The log line number.
     - parameter column:                    The log column number.
     - parameter function:                  The log function.
     - parameter date:                      The log date.

     - returns: A formatted string.
     */
    func format(description: String?, average: Double, relativeStandardDeviation: Double, file: String, line: Int, column: Int, function: String, date: Date) -> String {

        let arguments = components.map { (component: Component) -> CVarArg in
            switch component {
            case let .date(dateFormat):
                return format(date: date, dateFormat: dateFormat)
            case let .file(fullPath, fileExtension):
                return format(file: file, fullPath: fullPath, fileExtension: fileExtension)
            case .function:
                return String(function)
            case .line:
                return String(line)
            case .column:
                return String(column)
            case .level:
                return format(description: description)
            case .message:
                return format(average: average, relativeStandardDeviation: relativeStandardDeviation)
            case .location:
                return format(file: file, line: line)
            case let .block(block):
                return block().flatMap({ String(describing: $0) }) ?? ""
            }
        }

        return String(format: format, arguments: arguments)
    }
}

private extension Formatter {
    /**
     Formats a date with the specified date format.

     - parameter date:       The date.
     - parameter dateFormat: The date format.

     - returns: A formatted date.
     */
    func format(date: Date, dateFormat: String) -> String {
        // One lock over both steps, or another thread could change the format in between.
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        dateFormatter.dateFormat = dateFormat
        return dateFormatter.string(from: date)
    }

    /**
     Formats a file path with the specified parameters.

     - parameter file:          The file path.
     - parameter fullPath:      Whether the full path should be included.
     - parameter fileExtension: Whether the file extension should be included.

     - returns: A formatted file path.
     */
    func format(file: String, fullPath: Bool, fileExtension: Bool) -> String {
        var file = file

        if !fullPath { file = file.lastPathComponent }
        if !fileExtension { file = file.stringByDeletingPathExtension }

        return file
    }

    /**
     Formats a Location component with a specified file path and line number.

     - parameter file: The file path.
     - parameter line: The line number.

     - returns: A formatted Location component.
     */
    func format(file: String, line: Int) -> String {
        return [
            format(file: file, fullPath: false, fileExtension: true),
            String(line)
        ].joined(separator: ":")
    }

    /**
     Formats a Level component.

     - parameter level: The Level component.

     - returns: A formatted Level component.
     */
    func format(level: Level) -> String {
        let text = level.description

        if let color = logger?.theme?.colors[level] {
            return text.withColor(color)
        }

        return text
    }

    /**
     Formats a measure description.

     - parameter description: The measure description.

     - returns: A formatted measure description.
     */
    func format(description: String?) -> String {
        var text = "MEASURE"

        if let color = logger?.theme?.colors[.debug] {
            text = text.withColor(color)
        }

        if let description = description {
            text = "\(text) \(description)"
        }

        return text
    }

    /**
     Formats an average time and a relative standard deviation.

     - parameter average:                   The average time.
     - parameter relativeStandardDeviation: The relative standard deviation.

     - returns: A formatted average time and relative standard deviation.
     */
    func format(average: Double, relativeStandardDeviation: Double) -> String {
        let average = format(average: average)
        let relativeStandardDeviation = format(relativeStandardDeviation: relativeStandardDeviation)

        return "Time: \(average) sec (\(relativeStandardDeviation) STDEV)"
    }

    /**
     Formats an average time.

     - parameter average: An average time.

     - returns: A formatted average time.
     */
    func format(average: Double) -> String {
        return String(format: "%.3f", average)
    }

    /**
     Formats a list of durations.

     - parameter durations: A list of durations.

     - returns: A formatted list of durations.
     */
    func format(durations: [Double]) -> String {
        var format = Array(repeating: "%.6f", count: durations.count).joined(separator: ", ")
        format = "[\(format)]"

        return String(format: format, arguments: durations.map { $0 as CVarArg })
    }

    /**
     Formats a standard deviation.

     - parameter standardDeviation: A standard deviation.

     - returns: A formatted standard deviation.
     */
    func format(standardDeviation: Double) -> String {
        return String(format: "%.6f", standardDeviation)
    }

    /**
     Formats a relative standard deviation.

     - parameter relativeStandardDeviation: A relative standard deviation.

     - returns: A formatted relative standard deviation.
     */
    func format(relativeStandardDeviation: Double) -> String {
        return String(format: "%.3f%%", relativeStandardDeviation)
    }
}

extension Formatters {
    public static let `default` = Formatter("[%@] %@ %@: %@", [
        .date("yyyy-MM-dd HH:mm:ss.SSS"),
        .location,
        .level,
        .message
    ])

    public static let minimal = Formatter("%@ %@: %@", [
        .location,
        .level,
        .message
    ])

    public static let detailed = Formatter("[%@] %@.%@:%@ %@: %@", [
        .date("yyyy-MM-dd HH:mm:ss.SSS"),
        .file(fullPath: false, fileExtension: false),
        .function,
        .line,
        .level,
        .message
    ])
}
