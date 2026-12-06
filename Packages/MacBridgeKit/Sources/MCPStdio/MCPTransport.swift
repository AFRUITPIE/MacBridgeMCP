public import Foundation

/// Moves newline-delimited JSON-RPC messages.
public protocol MCPTransport: Sendable {
    /// Each element is one message, without the trailing newline.
    func messages() -> AsyncThrowingStream<Data, any Error>
    /// Writes one message followed by a newline.
    func send(_ message: Data) async throws
}

/// stdin/stdout. stdout carries only protocol messages; diagnostics go to stderr.
public actor StdioTransport: MCPTransport {
    private let input: FileHandle
    private let output: FileHandle

    public init(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) {
        self.input = input
        self.output = output
    }

    public nonisolated func messages() -> AsyncThrowingStream<Data, any Error> {
        let input = self.input
        return AsyncThrowingStream { continuation in
            // Read on a dedicated thread: FileHandle reads block.
            let thread = Thread {
                var buffer = Data()
                while true {
                    let chunk = input.availableData
                    if chunk.isEmpty { break }  // EOF: the client closed stdin.
                    buffer.append(chunk)
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        let line = buffer[buffer.startIndex..<newline]
                        buffer.removeSubrange(buffer.startIndex...newline)
                        if !line.isEmpty { continuation.yield(Data(line)) }
                    }
                }
                if !buffer.isEmpty { continuation.yield(buffer) }
                continuation.finish()
            }
            thread.name = "MCP stdin"
            thread.start()
        }
    }

    public func send(_ message: Data) async throws {
        var framed = message
        framed.append(0x0A)
        try output.write(contentsOf: framed)
    }
}

/// An in-memory transport for tests: feed lines in, read what the server wrote.
public final class InMemoryTransport: MCPTransport {
    private let inbound: AsyncThrowingStream<Data, any Error>
    private let inboundFeed: AsyncThrowingStream<Data, any Error>.Continuation
    public let outbound: AsyncStream<Data>
    private let outboundFeed: AsyncStream<Data>.Continuation

    public init() {
        (inbound, inboundFeed) = AsyncThrowingStream.makeStream(of: Data.self)
        (outbound, outboundFeed) = AsyncStream.makeStream(of: Data.self)
    }

    public func messages() -> AsyncThrowingStream<Data, any Error> { inbound }

    public func send(_ message: Data) async throws {
        outboundFeed.yield(message)
    }

    /// Delivers a message to the server.
    public func deliver(_ message: Data) {
        inboundFeed.yield(message)
    }

    /// Closes the server's input, as if the client exited.
    public func closeInput() {
        inboundFeed.finish()
    }
}
