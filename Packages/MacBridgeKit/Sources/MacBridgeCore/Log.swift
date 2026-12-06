public import os

/// Diagnostics go to the unified log. Never log the user's personal content:
/// interpolate only counts, codes, tool names, and error types.
public enum Log {
    public static let subsystem = "com.haydenhong.MacBridgeMCP"

    public static let core = Logger(subsystem: subsystem, category: "core")
    public static let tools = Logger(subsystem: subsystem, category: "tools")
    public static let ipc = Logger(subsystem: subsystem, category: "ipc")
    public static let integrations = Logger(subsystem: subsystem, category: "integrations")
    public static let app = Logger(subsystem: subsystem, category: "app")
}
