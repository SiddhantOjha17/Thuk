/// Thuk Share Extension
///
/// Appears in the iOS share sheet when the user shares any image.
/// Immediately uploads the image to the Thuk backend — no extra taps.
///
/// Flow:
///   User taps share → taps Thuk → this sheet appears → auto-uploads → auto-dismisses.

import SwiftUI
import UniformTypeIdentifiers
import Security

// Change this alongside `kBaseURL` in the main app's APIClient.swift when the
// backend environment changes — kept as a single named constant here (rather
// than shared source) since this target deliberately has no dependency on
// the main app target.
private let kBaseURL = URL(string: "https://thuk-production.up.railway.app")!

final class ShareViewController: UIViewController {

    // MARK: - State

    fileprivate enum UploadState {
        case uploading
        case success(String)
        case error(String)
    }

    private var uploadState: UploadState = .uploading {
        didSet { updateUI() }
    }

    // MARK: - UI

    private var hostingController: UIHostingController<AnyView>?

    override func viewDidLoad() {
        super.viewDidLoad()

        // Semi-transparent background behind the card
        view.backgroundColor = UIColor.black.withAlphaComponent(0.45)

        let tap = UITapGestureRecognizer(target: self, action: #selector(backgroundTapped))
        tap.delegate = self
        view.addGestureRecognizer(tap)

        embedCard()
        Task { await loadAndUpload() }
    }

    private func embedCard() {
        let card = ShareCard(state: .uploading, onDismiss: { [weak self] in
            self?.finish()
        })
        let host = UIHostingController(rootView: AnyView(card))
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        hostingController = host
    }

    private func updateUI() {
        let state = uploadState
        hostingController?.rootView = AnyView(
            ShareCard(state: state, onDismiss: { [weak self] in self?.finish() })
        )
    }

    @objc private func backgroundTapped() {
        finish()
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: [])
    }

    // MARK: - Upload

    private func loadAndUpload() async {
        // 1. Extract image from share context
        guard let imageData = await extractImageData() else {
            uploadState = .error("No image found.")
            return
        }

        // 2. Read auth token from shared Keychain
        guard var token = SharedKeychain.get("access_token") else {
            uploadState = .error("Not signed in to Thuk.")
            return
        }

        let uploadId = UUID()   // the same id on retry, so nothing is saved twice

        // 3. Upload — access tokens expire after 15 min, so refresh once on 401
        // (the main app refreshes on its own schedule, but the extension can run
        // long after the app was last opened, so its cached token may be stale)
        do {
            let summary: String
            do {
                summary = try await uploadImage(imageData, token: token, uploadId: uploadId)
            } catch UploadError.unauthorized {
                guard let refreshed = try? await refreshAccessToken() else {
                    uploadState = .error("Session expired. Open Thuk to sign in again.")
                    return
                }
                token = refreshed
                summary = try await uploadImage(imageData, token: token, uploadId: uploadId)
            }
            uploadState = .success(summary)
            // Auto-dismiss after showing success briefly
            try? await Task.sleep(for: .seconds(3))
            finish()
        } catch UploadError.rejected(let message) {
            uploadState = .error(message)
        } catch {
            uploadState = .error("Upload failed. Try again from the app.")
        }
    }

    private func refreshAccessToken() async throws -> String {
        guard let refreshToken = SharedKeychain.get("refresh_token") else {
            throw UploadError.unauthorized
        }
        let url = kBaseURL.appendingPathComponent("/auth/refresh")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["refresh_token": refreshToken])

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
            throw UploadError.unauthorized
        }
        struct TokenResponse: Decodable {
            let accessToken: String
            let refreshToken: String
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let tokens = try decoder.decode(TokenResponse.self, from: data)
        SharedKeychain.set(tokens.accessToken, key: "access_token")
        SharedKeychain.set(tokens.refreshToken, key: "refresh_token")
        return tokens.accessToken
    }

    private func extractImageData() async -> Data? {
        guard
            let item     = extensionContext?.inputItems.first as? NSExtensionItem,
            let provider = item.attachments?.first(where: {
                $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            })
        else { return nil }

        return await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.image.identifier) { result, _ in
                var data: Data?
                if let url   = result as? URL   { data = try? Data(contentsOf: url) }
                else if let img = result as? UIImage { data = img.jpegData(compressionQuality: 0.85) }
                else if let raw = result as? Data    { data = raw }
                continuation.resume(returning: data)
            }
        }
    }

    /// Uploads the image and returns a one-line summary of what was imported.
    private func uploadImage(_ data: Data, token: String, uploadId: UUID) async throws -> String {
        let url      = kBaseURL.appendingPathComponent("/api/chat/image")
        let boundary = UUID().uuidString

        var request        = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let dateFormat = DateFormatter()
        dateFormat.dateFormat = "yyyy-MM-dd"

        var body = Data()
        for (name, value) in ["upload_id": uploadId.uuidString, "local_date": dateFormat.string(from: .now)] {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        body.append("--\(boundary)\r\n")
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"receipt.jpg\"\r\n")
        body.append("Content-Type: image/jpeg\r\n\r\n")
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n")
        request.httpBody = body

        let (responseData, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 401 { throw UploadError.unauthorized }
        if http.statusCode == 422,
           let error = try? JSONDecoder().decode([String: String].self, from: responseData),
           let detail = error["detail"] {
            throw UploadError.rejected(detail)
        }
        guard 200..<300 ~= http.statusCode else { throw URLError(.badServerResponse) }
        return Self.summary(of: responseData)
    }

    private static func summary(of data: Data) -> String {
        struct Response: Decodable {
            struct Card: Decodable {
                struct Row: Decodable { let status: String; let needs_category: Bool }
                let rows: [Row]
            }
            let import_result: Card?
        }
        guard let rows = (try? JSONDecoder().decode(Response.self, from: data))?.import_result?.rows
        else { return "Expense logged successfully" }

        let added = rows.filter { $0.status == "saved" }
        let unsure = added.filter(\.needs_category).count
        if added.isEmpty { return "Nothing new. Open Thuk to review." }
        if unsure == 0 { return "\(added.count) added" }
        return "\(added.count) added, \(unsure) to categorise. Open Thuk."
    }
}

private enum UploadError: Error {
    case unauthorized
    case rejected(String)
}

// MARK: - Gesture delegate (only dismiss on background tap, not card tap)

extension ShareViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gr: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        touch.view == view
    }
}

// MARK: - Shared Keychain (duplicated here so extension has no dependency on main app)

private enum SharedKeychain {
    private static let service     = "com.siddhant.thuk"
    private static let accessGroup = "group.com.siddhant.thuk"

    static func get(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String:           kSecClassGenericPassword,
            kSecAttrService as String:     service,
            kSecAttrAccount as String:     key,
            kSecAttrAccessGroup as String: accessGroup,
            kSecReturnData as String:      true,
            kSecMatchLimit as String:      kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, key: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String:           kSecClassGenericPassword,
            kSecAttrService as String:     service,
            kSecAttrAccount as String:     key,
            kSecAttrAccessGroup as String: accessGroup,
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        SecItemAdd(item as CFDictionary, nil)
    }
}

// MARK: - SwiftUI card UI

private struct ShareCard: View {
    let state: ShareViewController.UploadState
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Drag handle
            Capsule()
                .fill(Color.white.opacity(0.2))
                .frame(width: 36, height: 4)
                .padding(.top, 10)
                .padding(.bottom, 16)

            HStack(spacing: 16) {
                statusIcon
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.6))
                }
                Spacer()
                if case .error = state {
                    Button("Dismiss", action: onDismiss)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color(hex: "6366F1"))
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 28)
        }
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(hex: "1C1C1E"))
                .ignoresSafeArea(edges: .bottom)
        )
        .animation(.easeInOut(duration: 0.25), value: title)
    }

    @ViewBuilder
    private var statusIcon: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(hex: "6366F1").opacity(0.15))
                .frame(width: 44, height: 44)
            switch state {
            case .uploading:
                ProgressView()
                    .tint(Color(hex: "6366F1"))
            case .success:
                Image(systemName: "checkmark")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(hex: "10B981"))
            case .error:
                Image(systemName: "xmark")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(hex: "F43F5E"))
            }
        }
    }

    private var title: String {
        switch state {
        case .uploading: "Processing receipt..."
        case .success:   "Added to Thuk"
        case .error:     "Could not upload"
        }
    }

    private var subtitle: String {
        switch state {
        case .uploading: "Extracting transaction details"
        case .success(let summary): summary
        case .error(let msg): msg
        }
    }
}

// MARK: - Helpers

private extension Data {
    mutating func append(_ string: String) {
        if let data = string.data(using: .utf8) { append(data) }
    }
}

private extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        if s.count == 3 { s = s.flatMap { [$0, $0] }.map(String.init).joined() }
        var n: UInt64 = 0
        Scanner(string: s).scanHexInt64(&n)
        self.init(
            .sRGB,
            red:   Double((n >> 16) & 0xFF) / 255,
            green: Double((n >>  8) & 0xFF) / 255,
            blue:  Double( n        & 0xFF) / 255
        )
    }
}
