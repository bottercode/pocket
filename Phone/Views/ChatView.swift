import PocketKit
import SwiftUI

struct ChatView: View {
    @Environment(AppModel.self) private var model
    @State private var draft = ""
    @State private var notSent = false
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 28) {
                        if model.conversation.turns.isEmpty {
                            EmptyChat()
                        }
                        ForEach(model.conversation.turns) { turn in
                            TurnView(turn: turn)
                                .id(turn.id)
                        }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: model.conversation) { _, conversation in
                    if let last = conversation.turns.last {
                        withAnimation { scroller.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { composer }
            .navigationTitle(model.macName ?? "Pocket")
            .navigationSubtitle(connectionWords)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("New chat", systemImage: "square.and.pencil") { model.newChat() }
                        Button("Forget this Mac", systemImage: "xmark.circle", role: .destructive) { model.forget() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
    }

    private var connectionWords: String {
        switch (model.channel?.state ?? .off, model.macOnline) {
        case (.open, true): "Connected"
        case (.open, false): "Your Mac is offline"
        default: "Connecting…"
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Ask Pocket", text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .focused($typing)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.thinMaterial, in: .rect(cornerRadius: 20))
                .submitLabel(.send)
                .onSubmit(send)
            if let running = model.conversation.running {
                Button {
                    model.stop(running)
                } label: {
                    Image(systemName: "stop.circle.fill").font(.system(size: 34))
                }
                .tint(.red)
                .accessibilityLabel("Stop")
            } else {
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 34))
                }
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || !model.isConnected)
                .accessibilityLabel("Send")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .alert("Your Mac isn't connected", isPresented: $notSent) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Nothing was sent. Check that your Mac is awake and Case is running; Pocket keeps trying.")
        }
    }

    private func send() {
        guard model.conversation.running == nil else { return }
        if model.ask(draft) {
            draft = ""
        } else if !draft.trimmingCharacters(in: .whitespaces).isEmpty {
            notSent = true
        }
    }
}

private struct EmptyChat: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "sparkles").font(.largeTitle).foregroundStyle(.tint)
            Text("Ask for anything, here or on your Mac.").font(.headline)
            Text("Text someone, find where you are, run a Shortcut, or work on your Mac. Anything risky waits for your OK.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 120)
    }
}
