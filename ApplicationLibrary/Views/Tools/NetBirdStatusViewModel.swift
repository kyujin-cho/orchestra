import Foundation
import Libbox
import Library
import Perception
import SwiftUI

public struct NetBirdEndpointData: Identifiable, Sendable {
    public var id: String {
        endpointTag
    }

    public let endpointTag: String
    /// One of LibboxNetBirdStateIdle, Connecting, Connected or NeedsLogin.
    public let state: String
    public let managementURL: String
    public let localIPv4: String
    public let localIPv6: String
    public let fqdn: String
    public let connectedPeers: Int32
    public let totalPeers: Int32
    public let selectedExitNode: String
    public let availableExitNodes: [String]
    /// SSO session deadline in Unix milliseconds, 0 when management reported none.
    public let sessionExpiresAt: Int64
    public let collisionWarning: String
    public let lastError: String

    public var isConnected: Bool {
        state == LibboxNetBirdStateConnected
    }

    public var needsLogin: Bool {
        state == LibboxNetBirdStateNeedsLogin
    }

    public var sessionExpiryDate: Date? {
        sessionExpiresAt > 0 ? Date(timeIntervalSince1970: TimeInterval(sessionExpiresAt) / 1000) : nil
    }
}

@MainActor
@Perceptible
public final class NetBirdStatusViewModel: BaseViewModel {
    public var endpoints: [NetBirdEndpointData] = []
    public var isSubscribed = false

    // The NetBird RPCs ship with the orchestra libbox at API version 5. An
    // older service without them answers Unimplemented, which onError treats
    // like no NetBird endpoint.
    private nonisolated static let minAPIVersionNetBird: Int32 = 5

    @PerceptionIgnored private var statusSubscription: LibboxNetBirdStatusSubscription?

    public func subscribe() {
        guard !isSubscribed else { return }
        isSubscribed = true

        let handler = StatusHandler(self)
        Task { [weak self] in
            do {
                let subscription = try await Task.detached { () -> LibboxNetBirdStatusSubscription? in
                    let client = try CommandTarget.standaloneClient()
                    var apiVersion: Int32 = 0
                    try client.getAPIVersion(&apiVersion)
                    guard apiVersion >= Self.minAPIVersionNetBird else { return nil }
                    return try client.subscribeNetBirdStatus(handler)
                }.value
                guard let self else { return }
                guard let subscription else {
                    self.isSubscribed = false
                    self.endpoints = []
                    return
                }
                self.statusSubscription = subscription
            } catch {
                guard let self else { return }
                self.isSubscribed = false
                self.endpoints = []
            }
        }
    }

    public func cancel() {
        try? statusSubscription?.close()
        statusSubscription = nil
        isSubscribed = false
        endpoints = []
    }

    public func endpoint(tag: String) -> NetBirdEndpointData? {
        endpoints.first { $0.endpointTag == tag }
    }

    /// Selects the exit node netID, or none when netID is empty.
    public func setExitNode(endpointTag: String, netID: String) async {
        do {
            try await Task.detached {
                try CommandTarget.standaloneClient().setNetBirdExitNode(endpointTag, netID: netID)
            }.value
        } catch {
            alert = AlertState(action: "set exit node", error: error)
        }
    }

    public func logout(endpointTag: String) async {
        do {
            try await Task.detached {
                try CommandTarget.standaloneClient().netBirdLogout(endpointTag)
            }.value
        } catch {
            alert = AlertState(action: "logout", error: error)
        }
    }

    private final class StatusHandler: NSObject, LibboxNetBirdStatusHandlerProtocol, @unchecked Sendable {
        private weak var viewModel: NetBirdStatusViewModel?

        init(_ viewModel: NetBirdStatusViewModel?) {
            self.viewModel = viewModel
        }

        func onStatusUpdate(_ status: LibboxNetBirdStatusUpdate?) {
            guard let status else { return }
            let endpoints = Self.convertUpdate(status)
            DispatchQueue.main.async { [self] in
                guard let viewModel, viewModel.isSubscribed else { return }
                viewModel.endpoints = endpoints
                #if os(iOS)
                    NetBirdSessionExpiryNotifier.update(endpoints)
                #endif
            }
        }

        func onError(_ message: String?) {
            DispatchQueue.main.async { [self] in
                guard let viewModel, viewModel.isSubscribed else { return }
                viewModel.isSubscribed = false
                viewModel.statusSubscription = nil
                viewModel.endpoints = []
                if let message {
                    viewModel.alert = AlertState(errorMessage: message)
                }
            }
        }

        private static func convertUpdate(_ status: LibboxNetBirdStatusUpdate) -> [NetBirdEndpointData] {
            var endpoints: [NetBirdEndpointData] = []
            if let iterator = status.endpoints() {
                while iterator.hasNext() {
                    if let endpoint = iterator.next() {
                        endpoints.append(convertEndpoint(endpoint))
                    }
                }
            }
            return endpoints
        }

        private static func convertEndpoint(_ endpoint: LibboxNetBirdEndpointStatus) -> NetBirdEndpointData {
            NetBirdEndpointData(
                endpointTag: endpoint.endpointTag,
                state: endpoint.state,
                managementURL: endpoint.managementURL,
                localIPv4: endpoint.localIPv4,
                localIPv6: endpoint.localIPv6,
                fqdn: endpoint.fqdn,
                connectedPeers: endpoint.connectedPeers,
                totalPeers: endpoint.totalPeers,
                selectedExitNode: endpoint.selectedExitNode,
                availableExitNodes: endpoint.availableExitNodes()?.toArray() ?? [],
                sessionExpiresAt: endpoint.sessionExpiresAt,
                collisionWarning: endpoint.collisionWarning,
                lastError: endpoint.lastError
            )
        }
    }
}
