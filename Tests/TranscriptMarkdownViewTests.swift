import AppKit
import Network
import SwiftUI
import Synchronization
import Testing
@testable import AgentsAloud

// Counts connections to a port on this Mac, standing in for a website.
private final class LocalListener: Sendable {
    private final class Counter: Sendable { let value = Mutex(0) }
    private let listener: NWListener
    private let counter = Counter()

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [counter] connection in
            counter.value.withLock { $0 += 1 }
            connection.cancel()
        }
        listener.start(queue: .global())
        try await waitUntil { self.listener.port?.rawValue ?? 0 != 0 }
    }

    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var connections: Int { counter.value.withLock { $0 } }
    func stop() { listener.cancel() }
}

@MainActor
struct TranscriptMarkdownViewTests {
    // Lays a view out in a window that is never shown.
    private func host(_ view: some View) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view.frame(width: 400, height: 300)))
        window.isReleasedWhenClosed = false
        window.layoutIfNeeded()
        return window
    }

    // An image link can carry information in its address, so displaying a
    // message must not be enough to send a request.
    @Test
    func showingAMessageNeverLoadsItsImages() async throws {
        let listener = try await LocalListener()
        defer { listener.stop() }
        let window = host(TranscriptMarkdownView(
            content: .markdown("Before\n\n![chart](http://127.0.0.1:\(listener.port)/secret.png)\n\nAfter")
        ))
        defer { window.close() }
        try await Task.sleep(for: .seconds(1))
        #expect(listener.connections == 0)
    }
}
