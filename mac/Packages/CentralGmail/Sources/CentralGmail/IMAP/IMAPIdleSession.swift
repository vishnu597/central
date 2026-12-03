// Adapted from Postline's IMAPClient (MIT, Copyright (c) 2026 Harshit Maurya), itself adapted
// from OpenOTP (MIT, Copyright (c) 2026 jeninh). See mac/THIRD_PARTY_NOTICES.md.
// Changes: runs over an abstract `IMAPTransport`, parses responses with `IMAPResponse`, stays
// in IDLE while reporting each change instead of leaving IDLE on the first one, detects a
// dead connection after DONE, and drops the message search/fetch commands (IMAP is used only
// as a change hint; content always comes from the Gmail API).

import Foundation

/// How one IDLE command ended.
public enum IMAPIdleOutcome: Sendable, Equatable {
    /// The renewal interval elapsed, DONE was sent and the server completed IDLE. Re-issue it.
    case renewed
    /// The server answered IDLE with a tagged response instead of `+` (RFC 2177 unsupported).
    case unsupported
}

/// One IMAP connection used only for SASL XOAUTH2 sign-in, `SELECT INBOX` and IDLE.
actor IMAPIdleSession {
    private let transport: any IMAPTransport
    private var buffer = Data()
    private var tagCounter = 0
    private var doneSent = false

    init(transport: any IMAPTransport) { self.transport = transport }

    /// Opens the transport and reads the server greeting.
    func connect() async throws {
        try await transport.open()
        let greeting = try await readLine()
        switch IMAPResponse.parse(greeting) {
        case .untagged(.condition(let keyword, _)) where keyword == "OK" || keyword == "PREAUTH": return
        default: throw IMAPError.unexpectedGreeting(greeting)
        }
    }

    /// SASL XOAUTH2. A failed attempt gets a `+ <base64 JSON>` challenge, which must be
    /// answered with an empty line before the server sends the tagged NO.
    func authenticate(email: String, accessToken: String) async throws {
        let tag = nextTag()
        try await send("\(tag) AUTHENTICATE XOAUTH2 \(XOAuth2.initialResponse(email: email, accessToken: accessToken))\r\n")
        var failure: XOAuth2Failure?
        while true {
            switch IMAPResponse.parse(try await readLine()) {
            case .continuation(let text):
                failure = XOAuth2Failure.decode(challenge: text) ?? failure
                try await send("\r\n")
            case .tagged(let t, let status, _) where t == tag:
                if status == .ok { return }
                throw IMAPError.authenticationFailed(failure)
            case .untagged(.bye):
                throw IMAPError.connectionClosed
            default:
                continue
            }
        }
    }

    func selectInbox() async throws {
        try await command("SELECT \"INBOX\"")
    }

    /// RFC 2177 IDLE. Reports every mailbox change through `onChange` while staying in IDLE,
    /// and sends DONE after `renewAfter` (Gmail drops idle connections after ~29 minutes).
    /// If the server doesn't complete IDLE within `doneTimeout` of DONE, the connection is
    /// presumed dead: it's closed and `IMAPError.timedOut` is thrown.
    func idle(renewAfter: Duration, doneTimeout: Duration,
              onChange: @escaping @Sendable (IMAPUntagged) async -> Void) async throws -> IMAPIdleOutcome {
        let tag = nextTag()
        doneSent = false
        try await send("\(tag) IDLE\r\n")

        waiting: while true {
            switch IMAPResponse.parse(try await readLine()) {
            case .continuation: break waiting
            case .tagged(let t, _, _) where t == tag: return .unsupported
            case .untagged(.bye): throw IMAPError.connectionClosed
            case .untagged(let response) where response.isMailboxChange: await onChange(response)
            default: continue
            }
        }

        let transport = transport
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(for: renewAfter)
                await self?.sendDone()
                try await Task.sleep(for: doneTimeout)
                await self?.markTimedOut()
                await transport.close()
            } catch {}
        }
        defer { timer.cancel() }

        while true {
            let line: String
            do { line = try await readLine() } catch {
                if timedOut { throw IMAPError.timedOut }
                throw error
            }
            switch IMAPResponse.parse(line) {
            case .tagged(let t, let status, let text) where t == tag:
                guard status == .ok else { throw IMAPError.commandFailed(text) }
                return .renewed
            case .untagged(.bye): throw IMAPError.connectionClosed
            case .untagged(let response) where response.isMailboxChange: await onChange(response)
            default: continue
            }
        }
    }

    func close() async {
        await transport.close()
    }

    // MARK: - Plumbing

    private var timedOut = false
    private func markTimedOut() { timedOut = true }

    /// DONE exactly once per IDLE.
    private func sendDone() async {
        guard !doneSent else { return }
        doneSent = true
        try? await send("DONE\r\n")
    }

    @discardableResult
    private func command(_ command: String) async throws -> [String] {
        let tag = nextTag()
        try await send("\(tag) \(command)\r\n")
        var lines: [String] = []
        while true {
            let line = try await readLine()
            lines.append(line)
            switch IMAPResponse.parse(line) {
            case .tagged(let t, let status, let text) where t == tag:
                if status == .ok { return lines }
                throw IMAPError.commandFailed(text)
            case .untagged(.bye): throw IMAPError.connectionClosed
            default: continue
            }
        }
    }

    private func nextTag() -> String {
        tagCounter += 1
        return "C\(tagCounter)"
    }

    private func send(_ string: String) async throws {
        try await transport.send(Data(string.utf8))
    }

    /// Next CRLF-terminated line. Literals (`{n}`) don't occur in the responses this session
    /// reads (greeting, AUTHENTICATE, SELECT, IDLE) and are passed through as plain lines.
    private func readLine() async throws -> String {
        while true {
            if let range = buffer.firstRange(of: Data([0x0D, 0x0A])) {
                let line = buffer[buffer.startIndex..<range.lowerBound]
                buffer.removeSubrange(buffer.startIndex..<range.upperBound)
                return String(decoding: line, as: UTF8.self)
            }
            let chunk = try await transport.receive()
            try Task.checkCancellation()
            buffer.append(chunk)
            if buffer.count > 1_048_576 { throw IMAPError.commandFailed("response line too long") }
        }
    }
}
