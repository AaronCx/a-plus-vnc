import Foundation
import Network
import PlusRFB

/// The in-memory fake Mac behind a listener on the loopback address
/// (design 10.2), so that PlusARD's public backend reaches it as it would
/// reach a Mac: through PlusRFB's `NetworkByteStream`, a real socket and
/// TCP's own cuts. One connection; loopback only.
final class LoopbackMac: @unchecked Sendable {
    let mac: FakeMac
    private(set) var port = 0
    private let queue = DispatchSerialQueue(label: "plusard.tests.loopback")
    private let listener: NWListener
    private var connection: NWConnection?

    init?(mac: FakeMac) {
        self.mac = mac
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: parameters) else { return nil }
        self.listener = listener
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 10) == .success, let bound = listener.port?.rawValue else {
            listener.cancel()
            return nil
        }
        port = Int(bound)
    }

    func stop() {
        queue.async {
            self.listener.cancel()
            self.connection?.cancel()
        }
    }

    /// Runs on the listener's queue.
    private func accept(_ connection: NWConnection) {
        guard self.connection == nil else { return connection.cancel() }
        self.connection = connection
        connection.start(queue: queue)
        mac.start(queue: queue) { [weak self] event in
            guard let self else { return }
            switch event {
            case .bytes(let data):
                connection.send(content: data, completion: .contentProcessed { _ in
                    self.mac.receive(maximumLength: 65_536)
                })
            case .ended:
                connection.cancel()
            case .ready, .sent:
                break
            }
        }
        mac.receive(maximumLength: 65_536)
        read(connection)
    }

    private func read(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.mac.send(data) }
            guard !complete, error == nil else { return self.mac.cancel() }
            self.read(connection)
        }
    }
}
