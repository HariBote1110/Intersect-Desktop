import Foundation

/// DXMT switches Secant turns on unless the user's environment already names them.
public enum DXMTTuningDefaults {
    /// The switches, in this order.
    public static let variables: [String] = [
        "SECANT_DXMT_FAST_MATH",
        "SECANT_DXMT_DEFER_QUERY_FLUSH",
        "SECANT_DXMT_COALESCE_EMPTY_SIGNAL",
    ]

    /// The value a default sets.
    public static let enabledValue = "1"

    /// The variables to set: every name in `variables` that is absent from `environment`, mapped to "1".
    /// A name that is present keeps its value, whatever it is ("0", "", or anything else), so the user can turn a switch off.
    public static func missing(in environment: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for name in variables where environment[name] == nil {
            result[name] = enabledValue
        }
        return result
    }

    /// Sets each missing variable in this process with setenv(name, "1", 0). The 0 means: do not overwrite a value that is already set.
    /// `environment` and `setter` are injected so tests do not touch the real process environment.
    public static func apply(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        setter: (String, String) -> Void = { name, value in setenv(name, value, 0) }
    ) {
        let defaults = missing(in: environment)
        for name in variables {
            if let value = defaults[name] {
                setter(name, value)
            }
        }
    }
}
