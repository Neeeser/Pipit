import PipitCore
import SwiftUI

/// One option in a list where a person picks one: a provider, a model, a
/// setting. A radio button when it can be chosen, a download button when it
/// has to be fetched first, and a bar while it downloads.
///
/// Every pick-one list in Settings and setup draws through this row, so a new
/// provider, model or option reads the same as the ones already there.
/// Dropdowns and segmented controls are for short labels and stay as they are.
struct ChoiceRow: View {
    enum Availability {
        /// Can be chosen now. `detail` is shown at the trailing edge, such as
        /// a size or a price; `delete` adds a Delete item when there is one.
        case ready(detail: String? = nil, delete: (() -> Void)? = nil)
        /// Has to be downloaded before it can be chosen.
        case needsDownload(size: String, isEnabled: Bool, start: () -> Void)
        /// `fraction` is nil for a step that cannot report how far it is,
        /// which draws a moving bar instead of one that sits still.
        case downloading(fraction: Double?, progress: String, cancel: () -> Void)
    }

    let title: String
    var caption: String?
    let isSelected: Bool
    let availability: Availability
    /// A line under the caption for something that went wrong, such as a
    /// download that stopped.
    var problem: String?
    /// A short tag beside the title, such as the choice Pipit recommends.
    var badge: String?
    /// The colour of the trailing detail, for one that reports a state.
    var detailTint: Color = .secondary
    /// Space around the row inside its click area, for a list outside a
    /// Form, which pads its own rows.
    var insets = EdgeInsets()
    let select: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if case .ready(let detail, _) = availability {
                // The whole row, its detail included, chooses it.
                Button(action: select) {
                    HStack(spacing: 10) {
                        Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        description
                        Spacer(minLength: 0)
                        if let detail {
                            Text(detail)
                                .font(.callout).foregroundStyle(detailTint)
                                .multilineTextAlignment(.trailing).lineLimit(2)
                                .frame(maxWidth: 200, alignment: .trailing)
                                // A long title truncates before a price does.
                                .layoutPriority(1)
                        }
                    }
                    .padding(insets)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel([title, badge, caption, detail].compactMap { $0 }.joined(separator: ", "))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle").foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    description
                    Spacer(minLength: 0)
                }
                .padding(insets)
            }
            trailing
        }
    }

    private var description: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(title).lineLimit(1).truncationMode(.middle)
                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                        .fixedSize()
                }
            }
            if let caption {
                Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if case .downloading(let fraction, let progress, _) = availability {
                HStack(spacing: 8) {
                    Group {
                        if let fraction {
                            ProgressView(value: fraction)
                        } else {
                            ProgressView().progressViewStyle(.linear)
                        }
                    }
                    .frame(maxWidth: 220)
                    Text(progress).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                .padding(.top, 4)
            } else if let problem {
                Text(problem).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder private var trailing: some View {
        switch availability {
        case .ready(_, let delete):
            if let delete {
                Menu {
                    Button("Delete", role: .destructive, action: delete)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More for \(title)")
            }
        case .needsDownload(let size, let isEnabled, let start):
            Button("Download \(size)", action: start)
                .controlSize(.small)
                .disabled(!isEnabled)
                .accessibilityLabel("Download \(title), \(size)")
        case .downloading(_, _, let cancel):
            Button("Cancel", action: cancel).controlSize(.small)
                .accessibilityLabel("Cancel downloading \(title)")
        }
    }
}

/// How an on-device engine is named wherever a person picks or sees it.
extension LocalTranscriptionModel {
    var title: String {
        switch self {
        case .parakeet: "Parakeet TDT v3"
        case .parakeetUltra: "Parakeet Ultra"
        case .cohere: "Cohere Transcribe"
        case .cohere2Nano: "Cohere Transcribe 2 Nano"
        case .cohere2: "Cohere Transcribe 2"
        case .whisper: "Whisper Large-v3-Turbo"
        case .canary: "Canary 1B v2"
        case .apple: "Apple Speech"
        }
    }

    /// What the engine is for, without its size, which its row shows beside it.
    var summary: String {
        switch self {
        case .apple: "Built in to your Mac"
        case .parakeet: "Fast. 25 languages"
        case .cohere2Nano: "More accurate. 14 languages"
        case .cohere2: "Most accurate. 14 languages"
        // The rest are shown only on a Mac that has them installed or chosen.
        case .cohere: "Slower and larger than Parakeet"
        case .whisper: "Slower and less accurate than Parakeet"
        case .parakeetUltra, .canary: "Experimental"
        }
    }
}
