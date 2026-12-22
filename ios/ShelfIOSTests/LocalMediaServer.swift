import Foundation
import Network

/// Serves one file over HTTP on 127.0.0.1, the way Drive serves a stream: byte ranges,
/// and a token in the URL that can expire at any moment.
final class LocalMediaServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LocalMediaServer")
    private let content: Data

    // Everything below is only touched on `queue`
    private var validToken = 1
    private var isSilent = false
    private var refusals = 0

    init(content: Data) throws {
        self.content = content
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data())
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    func url(token: Int) -> URL {
        URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/file.wav?tok=\(token)")!
    }

    /// The token the server accepts now
    var currentToken: Int { queue.sync { validToken } }
    /// Requests answered with 401
    var refusalCount: Int { queue.sync { refusals } }

    func expireToken() { queue.sync { validToken += 1 } }
    /// A silent server accepts requests for data but sends no more of it
    func setSilent(_ silent: Bool) { queue.sync { isSilent = silent } }

    // MARK: - HTTP

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, let data, error == nil else { return connection.cancel() }
            let buffer = buffer + data
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                return isComplete ? connection.cancel() : self.receive(on: connection, buffer: buffer)
            }
            self.answer(String(decoding: buffer[..<end.lowerBound], as: UTF8.self), on: connection)
        }
    }

    private func answer(_ request: String, on connection: NWConnection) {
        let token = Int(request.firstMatch(of: /tok=(\d+)/)?.1 ?? "") ?? 0
        guard token == validToken else {
            refusals += 1
            return send("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", on: connection)
        }
        var range = 0..<content.count
        if let match = request.firstMatch(of: /[Rr]ange: bytes=(\d+)-(\d*)/), let start = Int(match.1) {
            range = start..<min((Int(match.2) ?? content.count - 1) + 1, content.count)
        }
        let header = "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/wav\r\nAccept-Ranges: bytes\r\n"
            + "Content-Range: bytes \(range.lowerBound)-\(range.upperBound - 1)/\(content.count)\r\n"
            + "Content-Length: \(range.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] _ in
            self?.sendBody(range, token: token, on: connection)
        })
    }

    /// Sends a little at a time, so the player cannot hold the whole file in advance
    private func sendBody(_ range: Range<Int>, token: Int, on connection: NWConnection) {
        guard !range.isEmpty, token == validToken else { return connection.cancel() }
        guard !isSilent || range.count == 1 else {
            queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.sendBody(range, token: token, on: connection) }
            return
        }
        let next = min(range.lowerBound + 32_768, range.upperBound)
        connection.send(content: content[range.lowerBound..<next], completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { return connection.cancel() }
            self.queue.asyncAfter(deadline: .now() + 0.1) {
                self.sendBody(next..<range.upperBound, token: token, on: connection)
            }
        })
    }

    private func send(_ text: String, on connection: NWConnection) {
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
