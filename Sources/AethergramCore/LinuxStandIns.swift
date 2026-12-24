#if !canImport(os)
    import Foundation

    // Linux runs this package's tests and has no `os` module. These carry the parts of `Logger` and
    // `OSAllocatedUnfairLock` the package uses, for that alone.

    /// Logs nothing.
    package struct Logger: Sendable {
        package init(subsystem _: String, category _: String) {}

        package func debug(_: Message) {}
        package func info(_: Message) {}
        package func error(_: Message) {}

        package struct Message: ExpressibleByStringInterpolation {
            package init(stringLiteral _: String) {}
            package init(stringInterpolation _: StringInterpolation) {}

            package struct StringInterpolation: StringInterpolationProtocol {
                package init(literalCapacity _: Int, interpolationCount _: Int) {}
                package mutating func appendLiteral(_: String) {}
                package mutating func appendInterpolation(_: some Any, privacy _: Privacy? = nil) {}
            }
        }

        package enum Privacy {
            case `public`
        }
    }

    final class OSAllocatedUnfairLock<State>: @unchecked Sendable {
        enum Ownership {
            case notOwner
        }

        private let lock = NSLock()
        private var state: State

        init(initialState: State) {
            state = initialState
        }

        func withLock<Result>(_ body: (inout State) throws -> Result) rethrows -> Result {
            try lock.withLock { try body(&state) }
        }

        /// Checks nothing, because `NSLock` cannot say who holds it: a call back in hangs here, where
        /// Apple's lock traps.
        func precondition(_: Ownership) {}
    }
#endif
