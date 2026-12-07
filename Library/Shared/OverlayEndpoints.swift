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
