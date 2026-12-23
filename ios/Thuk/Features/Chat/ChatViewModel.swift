import Foundation
import AVFoundation

struct ChatMessage: Identifiable {
    enum Role { case user, assistant }
    let id = UUID()
    let role: Role
    let content: String
    var card: ImportResult? = nil
    let timestamp = Date.now
}

@MainActor
@Observable
final class ChatViewModel: NSObject, AVAudioRecorderDelegate {

    var messages: [ChatMessage] = []
    var inputText: String = ""
    var isLoading = false
    var isRecording = false
    var errorMessage: String?
    var categories: [CategoryResponse] = []

    /// Expenses on open cards still waiting for a category (shown as the tab badge).
    var pendingCategoryCount: Int {
        messages.compactMap(\.card).flatMap(\.rows).filter(\.needsCategory).count
    }

    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private let api = APIClient.shared

    // MARK: - Text message

    func sendText() async {
        let text = inputText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        inputText = ""
        await send(userText: text) {
            struct Body: Encodable { let text: String }
            return try await self.api.request("/api/chat/message", method: "POST", body: Body(text: text))
        }
    }

    // MARK: - Voice

    func startRecording() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)

            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".m4a")
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
            recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder?.delegate = self
            recorder?.record()
            recordingURL = url
            isRecording = true
        } catch {
            errorMessage = "Microphone unavailable."
        }
    }

    func stopRecordingAndSend() async {
        recorder?.stop()
        isRecording = false
        guard let url = recordingURL else { return }
        defer { try? FileManager.default.removeItem(at: url) }

        guard let audioData = try? Data(contentsOf: url) else {
            errorMessage = "Could not read recording."
            return
        }

        await send(userText: "Voice message") {
            try await self.api.uploadVoice(audioData)
        }
        recordingURL = nil
    }

    // MARK: - Image

    func sendImage(_ data: Data) async {
        let uploadId = UUID()
        await send(userText: "Receipt / screenshot") {
            try await self.api.uploadImage(data, uploadId: uploadId)
        }
    }

    // MARK: - Shared send logic

    private func send(userText: String, request: @escaping () async throws -> ChatResponse) async {
        messages.append(.init(role: .user, content: userText))
        isLoading = true
        errorMessage = nil
        do {
            let response = try await request()
            if let card = response.importResult {
                await loadCategories()
                if replace(card) {
                    messages.append(.init(role: .assistant, content: response.response))
                } else {
                    messages.append(.init(role: .assistant, content: response.response, card: card))
                }
            } else {
                messages.append(.init(role: .assistant, content: response.response))
            }
            // If the agent added/edited/deleted an expense, notify all views to reload
            let lower = response.response.lowercased()
            if response.importResult != nil
                || lower.contains("added") || lower.contains("deleted") || lower.contains("updated") {
                notifyDataChanged()
            }
        } catch let e as APIError {
            errorMessage = e.errorDescription
        } catch {
            errorMessage = "Something went wrong."
        }
        isLoading = false
    }

    // MARK: - Import cards

    /// Cards not yet dismissed, including ones created by the share sheet.
    func loadOpenImports() async {
        guard let cards: [ImportResult] = try? await api.request("/api/imports") else { return }
        if !cards.isEmpty { await loadCategories() }
        for card in cards where !replace(card) {
            messages.append(.init(role: .assistant, content: "", card: card))
        }
    }

    func setCategory(_ categoryId: UUID, for row: ImportRow, in card: ImportResult) async {
        struct Body: Encodable { let categoryId: UUID }
        await updateCard {
            try await self.api.request(
                "/api/imports/\(card.id)/rows/\(row.rowId)/category",
                method: "POST", body: Body(categoryId: categoryId)
            )
        }
    }

    func createCategory(named name: String, for row: ImportRow, in card: ImportResult) async {
        await loadCategories()
        if let existing = categories.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            await setCategory(existing.id, for: row, in: card)
            return
        }
        struct Body: Encodable { let name: String; let color: String }
        do {
            let category: CategoryResponse = try await api.request(
                "/api/categories", method: "POST", body: Body(name: name, color: "#6366F1")
            )
            categories.append(category)
            await setCategory(category.id, for: row, in: card)
        } catch {
            errorMessage = "Could not create the category."
        }
    }

    func addAnyway(_ row: ImportRow, in card: ImportResult) async {
        await updateCard {
            try await self.api.request("/api/imports/\(card.id)/rows/\(row.rowId)/add", method: "POST")
        }
    }

    func remove(expenseId: UUID, from card: ImportResult) async {
        do {
            try await api.requestNoBody("/api/expenses/\(expenseId)", method: "DELETE")
        } catch {
            errorMessage = "Could not remove that expense."
            return
        }
        // Reflect it locally: a finished chat card is no longer in the open list.
        let rows = card.rows.map { row in
            row.expenseId == expenseId ? row.removed() : row
        }
        _ = replace(ImportResult(id: card.id, createdAt: card.createdAt, rows: rows))
        notifyDataChanged()
    }

    func dismiss(_ card: ImportResult) async {
        do {
            try await api.requestNoBody("/api/imports/\(card.id)/dismiss", method: "POST")
        } catch {
            errorMessage = "Could not close the card."
            return
        }
        guard let index = messages.firstIndex(where: { $0.card?.id == card.id }) else { return }
        messages[index].card = nil
        if messages[index].content.isEmpty { messages.remove(at: index) }
    }

    private func updateCard(_ request: () async throws -> ImportResult) async {
        errorMessage = nil
        do {
            _ = replace(try await request())
            notifyDataChanged()
        } catch {
            errorMessage = "Could not update the card."
        }
    }

    /// Swap in a newer copy of a card already on screen. False if it isn't there.
    private func replace(_ card: ImportResult) -> Bool {
        guard let index = messages.firstIndex(where: { $0.card?.id == card.id }) else { return false }
        messages[index].card = card
        return true
    }

    private func loadCategories() async {
        if let loaded: [CategoryResponse] = try? await api.request("/api/categories") {
            categories = loaded
        }
    }
}

private extension ImportRow {
    func removed() -> ImportRow {
        ImportRow(
            rowId: rowId, status: "removed", skipReason: skipReason, amount: amount,
            currency: currency, expenseDate: expenseDate, merchant: merchant, category: nil,
            needsCategory: false, suggestedCategoryId: suggestedCategoryId, expenseId: nil
        )
    }
}
