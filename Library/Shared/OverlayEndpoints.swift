import Foundation
import Libbox

/// Overlay endpoints whose control-plane sockets need includeAllNetworks off.
///
/// The netbird and tailscale endpoints dial their coordination, relay and
/// WireGuard sockets from inside the Network Extension and rely on the system
/// exempting the provider's own sockets from the tunnel. includeAllNetworks
/// breaks that (FB16748087): the netbird endpoint refuses to start, and
/// tailscale is unreliable.
public enum OverlayEndpoints {
    public static let includeAllNetworksSensitiveTypes = ["netbird", "tailscale"]

    /// The includeAllNetworks-sensitive endpoint types the config uses, in
    /// includeAllNetworksSensitiveTypes order. Empty when the config has none
    /// or cannot be parsed.
    public static func includeAllNetworksSensitiveTypes(in configContent: String) -> [String] {
        guard let config = parse(configContent) as? [String: Any],
              let endpoints = config["endpoints"] as? [[String: Any]]
        else {
            return []
        }
        let types = Set(endpoints.compactMap { $0["type"] as? String })
        return includeAllNetworksSensitiveTypes.filter { types.contains($0) }
    }

    /// The absolute path of the NetBird config file (config_path) of the
    /// netbird endpoint tagged endpointTag, or of the only netbird endpoint
    /// when no endpoint has that tag. Relative paths resolve against
    /// baseDirectory as libbox does. Nil when there is no such endpoint, the
    /// config cannot be parsed, or the path uses environment variables.
    public static func netBirdConfigPath(endpointTag: String, in configContent: String, baseDirectory: URL) -> String? {
        guard let config = parse(configContent) as? [String: Any],
              let endpoints = config["endpoints"] as? [[String: Any]]
        else {
            return nil
        }
        let netBirdEndpoints = endpoints.filter { $0["type"] as? String == "netbird" }
        guard let endpoint = netBirdEndpoints.first(where: { $0["tag"] as? String == endpointTag }) ?? (netBirdEndpoints.count == 1 ? netBirdEndpoints[0] : nil) else {
            return nil
        }
        var path = endpoint["config_path"] as? String ?? ""
        if path.isEmpty {
            path = "netbird/config.json"
        }
        if path.contains("$") {
            return nil
        }
        if path.hasPrefix("/") {
            return path
        }
        return baseDirectory.appendingPathComponent(path).path
    }

    private static func parse(_ content: String) -> Any? {
        if let object = try? JSONSerialization.jsonObject(with: Data(content.utf8)) {
            return object
        }
        // Profiles may use JSON extensions (comments, trailing commas) that
        // libbox accepts; normalize them first.
        var error: NSError?
        guard let formatted = LibboxFormatConfig(content, &error), error == nil else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: Data(formatted.value.utf8))
    }
}
