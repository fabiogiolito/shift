import Foundation

/// Shares task dev servers on the tailnet with `tailscale serve`, so a task can be opened from any device on it.
/// Every call is a no-op (nil) when Tailscale is not installed or not running.
public struct Tailscale: Sendable {
    public init() {}

    /// The standalone app's CLI, Homebrew's, or the one inside the App Store app.
    static let candidates = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
                             "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]

    /// Serves `https://<this machine>.<tailnet>.ts.net:<port>` from the server on `localhost:<local>`, by default the same port.
    /// `localhost`, not 127.0.0.1: some servers (Astro, Vite) listen only on ::1, and Tailscale dials both.
    /// Returns the machine's tailnet host name, nil if it could not be shared.
    public func serve(port: Int, local: Int? = nil) async -> String? {
        guard let status = await run(["status", "--json"]),
              let json = try? JSONSerialization.jsonObject(with: Data(status.utf8)) as? [String: Any],
              json["BackendState"] as? String == "Running",
              let me = json["Self"] as? [String: Any],
              let dns = (me["DNSName"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !dns.isEmpty,
              await run(["serve", "--bg", "--https=\(port)", "http://localhost:\(local ?? port)"]) != nil
        else { return nil }
        return dns
    }

    /// The login of whoever this machine belongs to on the tailnet.
    public func ownerLogin() async -> String? {
        guard let status = await run(["status", "--json"]),
              let json = try? JSONSerialization.jsonObject(with: Data(status.utf8)) as? [String: Any],
              let id = (json["Self"] as? [String: Any])?["UserID"] as? NSNumber,
              let users = json["User"] as? [String: Any], let user = users[id.stringValue] as? [String: Any]
        else { return nil }
        return user["LoginName"] as? String
    }

    /// One of the owner's other Macs on the tailnet.
    public struct Machine: Equatable, Sendable {
        /// What Tailscale calls it, e.g. "studio".
        public var name: String
        /// e.g. "studio.tail1234.ts.net".
        public var host: String
        public var online: Bool
    }

    /// This Mac's tailnet host name and the same owner's other Macs. nil when Tailscale isn't running.
    public func macs() async -> (me: String, others: [Machine])? {
        guard let status = await run(["status", "--json"]),
              let json = try? JSONSerialization.jsonObject(with: Data(status.utf8)) as? [String: Any],
              json["BackendState"] as? String == "Running", let me = json["Self"] as? [String: Any],
              let host = (me["DNSName"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: ".")), !host.isEmpty
        else { return nil }
        let owner = me["UserID"] as? NSNumber
        let peers = (json["Peer"] as? [String: Any] ?? [:]).values.compactMap { $0 as? [String: Any] }
        let macs = peers.compactMap { peer -> Machine? in
            guard peer["OS"] as? String == "macOS", peer["UserID"] as? NSNumber == owner,
                  let dns = (peer["DNSName"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: ".")), !dns.isEmpty
            else { return nil }
            return Machine(name: peer["HostName"] as? String ?? dns, host: dns, online: peer["Online"] as? Bool ?? false)
        }
        return (host, macs.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }

    /// The local port this Mac serves on the tailnet at `port`, nil if it doesn't. A Mac can't reach its own tailnet
    /// address, so another app on it is reached there instead.
    public func localPort(servedAt port: Int) async -> Int? {
        guard let status = await run(["serve", "status", "--json"]),
              let json = try? JSONSerialization.jsonObject(with: Data(status.utf8)) as? [String: Any],
              let web = json["Web"] as? [String: Any],
              let site = web.first(where: { $0.key.hasSuffix(":\(port)") })?.value as? [String: Any],
              let proxy = ((site["Handlers"] as? [String: Any])?["/"] as? [String: Any])?["Proxy"] as? String
        else { return nil }
        return URLComponents(string: proxy)?.port
    }

    public func unserve(port: Int) async {
        _ = await run(["serve", "--https=\(port)", "off"])
    }

    /// stdout if the command exited 0.
    private func run(_ arguments: [String]) async -> String? {
        guard let cli = Self.candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        return await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: cli)
                process.arguments = arguments
                let out = Pipe()
                process.standardOutput = out
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return continuation.resume(returning: nil) }
                // `serve` waits for the user to enable HTTPS on a tailnet that has it off: give up instead.
                DispatchQueue.global().asyncAfter(deadline: .now() + 10) { if process.isRunning { process.terminate() } }
                // Read before waiting: `status --json` can outgrow the pipe's buffer.
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil)
            }
        }
    }
}
