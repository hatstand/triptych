import SwiftUI

/// Ask Gemma sheet for answering questions about a trip (online-only with clear offline notice).
public struct AskTripSheet: View {
    public let tripName: String
    public let isOnline: Bool
    public let onAsk: @Sendable (String) async throws -> String

    @Environment(\.dismiss) private var dismiss
    @State private var question: String = ""
    @State private var answer: String?
    @State private var errorMessage: String?
    @State private var isLoading: Bool = false

    private static let suggestions: [String] = [
        "When do I need to leave for the airport?",
        "What are my hotel check-in times and addresses?",
        "Summarize my transport connections.",
    ]

    public init(
        tripName: String,
        isOnline: Bool,
        onAsk: @escaping @Sendable (String) async throws -> String
    ) {
        self.tripName = tripName
        self.isOnline = isOnline
        self.onAsk = onAsk
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !isOnline {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "wifi.slash")
                                .foregroundStyle(TriptychTheme.warningFg)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("You're offline")
                                    .font(TriptychTheme.Typography.bodyBold)
                                    .foregroundStyle(TriptychTheme.ink)
                                Text("Ask Gemma needs an internet connection to answer questions about \(tripName). Your full itinerary remains available offline.")
                                    .font(TriptychTheme.Typography.small)
                                    .foregroundStyle(TriptychTheme.muted)
                            }
                        }
                        .triptychCard(accentBorder: TriptychTheme.attention)
                        .accessibilityIdentifier("ask.offlineNotice")
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Ask about \(tripName)")
                            .font(TriptychTheme.Typography.sectionTitle)
                            .foregroundStyle(TriptychTheme.ink)

                        TextField(
                            "When do I need to leave for the airport?",
                            text: $question,
                            axis: .vertical
                        )
                        .lineLimit(2...5)
                        .font(TriptychTheme.Typography.body)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(TriptychTheme.bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(TriptychTheme.line, lineWidth: 1)
                        }
                        .disabled(!isOnline || isLoading)
                        .accessibilityIdentifier("ask.questionField")

                        Button {
                            submit()
                        } label: {
                            HStack(spacing: 8) {
                                if isLoading {
                                    ProgressView().tint(.white)
                                } else {
                                    Image(systemName: "sparkles")
                                }
                                Text(isLoading ? "Asking Gemma…" : "Ask Gemma")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(TriptychPrimaryButtonStyle())
                        .disabled(!isOnline || isLoading || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("ask.submitButton")

                        if answer == nil && !isLoading {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Suggestions")
                                    .font(TriptychTheme.Typography.small)
                                    .foregroundStyle(TriptychTheme.muted)
                                ForEach(Self.suggestions, id: \.self) { prompt in
                                    Button {
                                        question = prompt
                                        if isOnline { submit() }
                                    } label: {
                                        Text(prompt)
                                            .font(TriptychTheme.Typography.small)
                                            .foregroundStyle(TriptychTheme.link)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.vertical, 4)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(!isOnline)
                                }
                            }
                            .padding(.top, 4)
                        }
                    }
                    .triptychCard()

                    if let errorMessage {
                        Text(errorMessage)
                            .font(TriptychTheme.Typography.small)
                            .foregroundStyle(TriptychTheme.dangerText)
                            .triptychCard(accentBorder: TriptychTheme.danger)
                            .accessibilityIdentifier("ask.errorText")
                    }

                    if let answer {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Image(systemName: "sparkles")
                                    .foregroundStyle(TriptychTheme.link)
                                Text("Answer")
                                    .font(TriptychTheme.Typography.sectionTitle)
                                    .foregroundStyle(TriptychTheme.ink)
                            }
                            Text(answer)
                                .font(TriptychTheme.Typography.body)
                                .foregroundStyle(TriptychTheme.ink)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(TriptychTheme.bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .triptychCard()
                        .accessibilityIdentifier("ask.answerCard")
                    }
                }
                .padding(16)
            }
            .background(TriptychTheme.bg)
            .navigationTitle("Ask Gemma")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("ask.doneButton")
                }
            }
        }
    }

    private func submit() {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isOnline else { return }
        isLoading = true
        errorMessage = nil
        Task {
            do {
                let response = try await onAsk(trimmed)
                await MainActor.run {
                    answer = response
                    isLoading = false
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    isLoading = false
                }
            }
        }
    }
}
