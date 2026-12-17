//
//  ClientTransport.swift
//  SwiftAgentKit
//
//  Created by Marvin Scanlon on 5/17/25.
//

import Foundation
import Logging
import MCP
import SwiftAgentKit
import System

actor ClientTransport: Transport {
    
    nonisolated let logger: Logging.Logger
    private let chunker: MessageChunker
    
    private let messageFilter: JSONRPCMessageFilter
    
    init(
        inPipe: Pipe,
        outPipe: Pipe,
        messageFilter: JSONRPCMessageFilter = JSONRPCMessageFilter(),
        logger: Logging.Logger? = nil
    ) {
        self.inPipe = inPipe
        self.outPipe = outPipe
        self.messageFilter = messageFilter
        let resolvedLogger = logger ?? SwiftAgentKitLogging.logger(
            for: .mcp("ClientTransport")
        )
        self.logger = resolvedLogger
        self.chunker = MessageChunker(
            logger: SwiftAgentKitLogging.logger(
                for: .mcp("MessageChunker"),
                metadata: SwiftAgentKitLogging.metadata(("transport", .string("client-stdio")))
            )
        )
        
        // Create message stream
        var continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation!
        self.messageStream = AsyncThrowingStream { continuation = $0 }
        self.messageContinuation = continuation
    }
    
    /// Establishes connection with the transport
    func connect() async throws {
        guard !isConnected else { return }
        isConnected = true
        #if canImport(Darwin)
        // A write to a server that has exited then fails with EPIPE instead of killing the host with SIGPIPE.
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif

        // One task processes the chunks, so they stay in the order they were read.
        let (chunks, chunkContinuation) = AsyncStream<Data>.makeStream()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                // End of file: the server closed its output, usually by exiting.
                handle.readabilityHandler = nil
                chunkContinuation.finish()
            } else {
                chunkContinuation.yield(data)
            }
        }
        readTask = Task { [weak self] in
            for await chunk in chunks { await self?.processReceivedData(chunk) }
            await self?.serverClosed()
        }
    }
    
    /// Disconnects from the transport
    func disconnect() async {
        guard isConnected else { return }
        isConnected = false
        messageContinuation.finish()
        outPipe.fileHandleForReading.readabilityHandler = nil
        readTask?.cancel()
        await chunker.clearBuffers()
        logger.info("Transport disconnected")
    }

    private func serverClosed() {
        guard isConnected else { return }
        logger.info("The MCP server closed its output")
        messageContinuation.finish()
    }
    
    /// Sends data, chunking only if necessary for large messages
    func send(_ data: Data, options: TransportSendOptions) async throws {
        guard isConnected else {
            throw MCPError.transportError(Errno(rawValue: ENOTCONN))
        }
        
        // Only chunk if message is large enough to need it
        // For compatibility with non-chunking servers, send small messages directly
        let maxDirectSize = MessageChunker.maxChunkSize - 100 // Leave room for overhead
        
        if data.count <= maxDirectSize {
            // Send directly without chunking overhead
            var messageWithNewline = data
            if data.last != UInt8(ascii: "\n") {
                messageWithNewline.append(UInt8(ascii: "\n"))
            }
            try inPipe.fileHandleForWriting.write(contentsOf: messageWithNewline)
        } else {
            // Message is large, use chunking
            let frames = await chunker.chunkMessage(data)
            for frame in frames {
                try inPipe.fileHandleForWriting.write(contentsOf: frame)
            }
        }
    }
    
    /// Receives data in an async sequence
    func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        return messageStream
    }
    
    // MARK: - Private
    
    private var inPipe: Pipe
    private var outPipe: Pipe
    private var isConnected = false
    private var readTask: Task<Void, Never>?
    private let messageStream: AsyncThrowingStream<Data, Swift.Error>
    private let messageContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var buffer = Data() // Buffer for incoming data
    
    /// Process received data in an actor-isolated context
    private func processReceivedData(_ data: Data) async {
        buffer.append(data)
        
        // Process complete lines (delimited by newlines)
        while let newlineIndex = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let lineData = buffer[..<newlineIndex]
            buffer.removeSubrange(...newlineIndex)
            
            guard let lineString = String(data: lineData, encoding: .utf8) else {
                logger.debug("Unable to decode line data")
                continue
            }
            
            let trimmedLine = lineString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty else { continue }
            
            // First check if this is a valid JSON-RPC message (non-chunked)
            if JSONRPCMessageValidator.isValidLine(trimmedLine) {
                // This is a complete JSON-RPC message, yield it directly
                let messageWithNewline = trimmedLine + "\n"
                if let messageData = messageWithNewline.data(using: .utf8) {
                    logger.debug("Yielding non-chunked message: \(trimmedLine)")
                    messageContinuation.yield(messageData)
                }
                continue
            }
            
            // Check if this looks like a frame (has the messageId:index:total: format)
            if isFrameFormat(trimmedLine) {
                // Try to process as a chunked frame
                do {
                    let frameData = Data(lineData) + Data([UInt8(ascii: "\n")])
                    if let completeMessage = try await chunker.processFrame(frameData) {
                        // We have a complete reassembled message
                        // Filter it to ensure it's valid JSON-RPC
                        let messageString = String(data: completeMessage, encoding: .utf8) ?? ""
                        let lines = messageString.components(separatedBy: .newlines)
                        var validMessages: [String] = []
                        
                        for line in lines {
                            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { continue }
                            
                            if JSONRPCMessageValidator.isValidLine(trimmed) {
                                validMessages.append(trimmed)
                            } else {
                                logger.debug("Filtered from reassembled message: \(trimmed)")
                            }
                        }
                        
                        // Yield valid messages if any
                        if !validMessages.isEmpty {
                            let filteredMessage = validMessages.joined(separator: "\n") + "\n"
                            if let filteredData = filteredMessage.data(using: .utf8),
                               let filtered = messageFilter.filterMessage(filteredData) {
                                logger.debug("Yielding reassembled message: \(validMessages.count) line(s)")
                                messageContinuation.yield(filtered)
                            }
                        }
                    }
                    // If nil, we're still waiting for more chunks
                } catch {
                    logger.debug("Not a valid frame, likely log output: \(trimmedLine)")
                }
            } else {
                // Not a JSON-RPC message and not a frame format - filter as log output
                logger.debug("Filtered log message: \(trimmedLine)")
            }
        }
    }
    
    /// Check if a line matches the frame format (messageId:index:total:...)
    private func isFrameFormat(_ line: String) -> Bool {
        let components = line.components(separatedBy: ":")
        // Frame format: messageId:chunkIndex:totalChunks:data
        // Need at least 4 components, and components 1 and 2 should be numbers
        guard components.count >= 4,
              let _ = Int(components[1]),
              let _ = Int(components[2]) else {
            return false
        }
        return true
    }
}