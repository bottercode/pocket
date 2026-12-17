import PocketKit
import SwiftUI

struct TurnView: View {
    @Environment(AppModel.self) private var model
    let turn: Turn

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(turn.question)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.accentColor.opacity(0.15), in: .rect(cornerRadius: 18))
                .frame(maxWidth: .infinity, alignment: .trailing)

            if !turn.steps.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(turn.steps) { step in
                        HStack(spacing: 10) {
                            if step.done {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                            Text(step.words)
                                .font(.subheadline)
                                .foregroundStyle(step.done ? .secondary : .primary)
                        }
                    }
                }
            }

            ForEach(turn.approvals) { approval in
                ApprovalCard(approval: approval)
            }

            if !turn.reply.isEmpty {
                Text(LocalizedStringKey(turn.reply))
                    .textSelection(.enabled)
            }

            switch turn.state {
            case .running where turn.steps.isEmpty && turn.reply.isEmpty:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Thinking").font(.subheadline).foregroundStyle(.secondary)
                }
            case .failed:
                Label(turn.error ?? "Something went wrong.", systemImage: "xmark.octagon").font(.subheadline).foregroundStyle(.red)
            case .lost:
                Label("Lost touch with your Mac while this ran. Check the Mac to see how it ended.", systemImage: "wifi.exclamationmark")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            default:
                EmptyView()
            }
        }
    }
}

private struct ApprovalCard: View {
    @Environment(AppModel.self) private var model
    let approval: Approval
    @State private var answered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(approval.title, systemImage: "hand.raised.fill")
                .font(.headline)
            if let detail = approval.detail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Don't", role: .cancel) { answer(false) }
                    .buttonStyle(.bordered)
                Spacer()
                Button("Allow") { answer(true) }
                    .buttonStyle(.borderedProminent)
            }
            .disabled(answered || !model.isConnected)
            .controlSize(.large)
        }
        .padding()
        .background(.orange.opacity(0.12), in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.orange.opacity(0.4)))
    }

    /// The card stays until the Mac says the approval closed; the buttons just stop taking a second tap.
    private func answer(_ yes: Bool) {
        answered = true
        model.decide(approval, yes: yes)
    }
}
