import Library
import Perception
import SwiftUI

/// Picks the NetBird exit node. None is selected by default: the endpoint
/// deselects exit nodes management auto-applies (decision D5).
@MainActor
public struct NetBirdExitNodePickerView: View {
    let viewModel: NetBirdStatusViewModel
    let endpointTag: String

    @Environment(\.dismiss) private var dismiss

    public init(viewModel: NetBirdStatusViewModel, endpointTag: String) {
        self.viewModel = viewModel
        self.endpointTag = endpointTag
    }

    private var endpoint: NetBirdEndpointData? {
        viewModel.endpoint(tag: endpointTag)
    }

    public var body: some View {
        WithPerceptionTracking {
            List {
                row(title: String(localized: "Disabled"), netID: "")
                ForEach(endpoint?.availableExitNodes ?? [], id: \.self) { netID in
                    row(title: netID, netID: netID)
                }
            }
            .navigationTitle("Exit Node")
            .onChangeCompat(of: endpoint?.isConnected != true) { notConnected in
                if notConnected {
                    dismiss()
                }
            }
        }
    }

    private func row(title: String, netID: String) -> some View {
        Button {
            select(netID: netID)
        } label: {
            HStack {
                Text(title)
                    .foregroundStyle(.foreground)
                    .lineLimit(1)
                Spacer()
                if (endpoint?.selectedExitNode ?? "") == netID {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        #if os(macOS)
        .buttonStyle(.plain)
        #endif
    }

    private func select(netID: String) {
        Task {
            await viewModel.setExitNode(endpointTag: endpointTag, netID: netID)
            dismiss()
        }
    }
}
