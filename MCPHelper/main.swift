import Dispatch
import Foundation
import os

signal(SIGPIPE, SIG_IGN)

private func writeJSONRPCResponse(_ response: MCPJSONRPCResponse) {
    do {
        let lineData = try MCPProtocol.encodeLine(response)
        try FileHandle.standardOutput.write(contentsOf: lineData)
    } catch {
        let message = Data("[snapcut-mcp] failed to encode JSON-RPC response: \(error)\n".utf8)
        try? FileHandle.standardError.write(contentsOf: message)
    }
}

let diskReader = HistoryDiskReader()
let dispatcher = MCPToolDispatcher(reader: diskReader)

while let rawLine = readLine(strippingNewline: true) {
    let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
        continue
    }

    guard let lineData = trimmed.data(using: .utf8) else {
        writeJSONRPCResponse(
            MCPJSONRPCResponse(
                id: nil,
                error: MCPJSONRPCError(
                    code: MCPJSONRPCError.parseError,
                    message: "Invalid UTF-8 input"
                )
            )
        )
        continue
    }

    let request: MCPJSONRPCRequest
    do {
        request = try MCPProtocol.decodeRequest(from: lineData)
    } catch {
        writeJSONRPCResponse(
            MCPJSONRPCResponse(
                id: nil,
                error: MCPJSONRPCError(
                    code: MCPJSONRPCError.parseError,
                    message: "Parse error: \(error.localizedDescription)"
                )
            )
        )
        continue
    }

    let responseBox = OSAllocatedUnfairLock<MCPJSONRPCResponse?>(initialState: nil)
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached(priority: .userInitiated) {
        let response = await dispatcher.handle(request)
        responseBox.withLock { $0 = response }
        semaphore.signal()
    }
    semaphore.wait()

    if let response = responseBox.withLock({ $0 }) {
        writeJSONRPCResponse(response)
    }
}

exit(0)
