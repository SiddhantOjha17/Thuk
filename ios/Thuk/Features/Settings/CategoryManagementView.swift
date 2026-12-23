import SwiftUI

struct CategoryManagementView: View {
    @State private var categories: [CategoryResponse] = []
    @State private var isLoading = true
    @State private var showEditor = false
    @State private var editingCategory: CategoryResponse?
    @State private var errorMessage: String?

    private let api = APIClient.shared

    var body: some View {
        ZStack {
            Color.thukBG.ignoresSafeArea()

            if isLoading {
                ProgressView().tint(Color.thukSecondary)
            } else {
                List {
                    ForEach(categories) { cat in
                        Button {
                            editingCategory = cat
                        } label: {
                            HStack(spacing: 12) {
                                CategoryIcon(name: cat.name, hexColor: cat.color, size: 32)
                                Text(cat.name)
                                    .font(.system(size: 15))
                                    .foregroundStyle(.white)
                                Spacer()
                                if cat.isDefault {
                                    Text("Default")
                                        .font(.system(size: 12))
                                        .foregroundStyle(Color.thukSecondary)
                                }
                            }
                        }
                        .listRowBackground(Color.thukSurface)
                        .swipeActions(edge: .trailing, allowsFullSwipe: !cat.isDefault) {
                            if !cat.isDefault {
                                Button(role: .destructive) {
                                    Task { await delete(cat) }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }

            if let err = errorMessage {
                VStack {
                    Spacer()
                    Text(err)
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .padding(12)
                        .background(Color.thukDanger)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(.bottom, 20)
                }
            }
        }
        .navigationTitle("Categories")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showEditor = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                }
                .tint(Color.thukAccent)
            }
        }
        .task { await load() }
        .sheet(isPresented: $showEditor) {
            CategoryEditorView { await load() }
        }
        .sheet(item: $editingCategory) { cat in
            CategoryEditorView(editing: cat) { await load() }
        }
    }

    private func load() async {
        isLoading = true
        categories = (try? await api.request("/api/categories")) ?? []
        isLoading = false
    }

    private func delete(_ cat: CategoryResponse) async {
        do {
            try await api.requestNoBody("/api/categories/\(cat.id)", method: "DELETE")
            categories.removeAll { $0.id == cat.id }
        } catch {
            errorMessage = "Could not delete category."
            try? await Task.sleep(for: .seconds(2))
            errorMessage = nil
        }
    }
}

// MARK: - Add/edit sheet

private struct CategoryEditorView: View {
    var editing: CategoryResponse? = nil
    let onSave: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var selectedColor = "6366F1"
    @State private var isLoading = false
    @State private var errorMessage: String?
    private let api = APIClient.shared

    private let palette = [
        "F97316", "38BDF8", "A78BFA", "FBBF24",
        "F472B6", "34D399", "9CA3AF", "6366F1",
        "EF4444", "14B8A6",
    ]

    var body: some View {
        NavigationStack {
            ZStack {
                Color.thukBG.ignoresSafeArea()
                VStack(spacing: 20) {
                    CategoryIcon(name: name.isEmpty ? "Tag" : name, hexColor: selectedColor, size: 52)
                        .padding(.top, 24)

                    HStack(spacing: 12) {
                        Image(systemName: "tag")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Color.thukSecondary)
                        TextField("Category name", text: $name)
                            .font(.system(size: 16))
                            .foregroundStyle(.white)
                            .autocorrectionDisabled()
                    }
                    .padding(16)
                    .background(Color.thukSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal, 20)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Color")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color.thukSecondary)
                            .padding(.horizontal, 20)

                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 12) {
                            ForEach(palette, id: \.self) { hex in
                                Circle()
                                    .fill(Color(hex: hex))
                                    .frame(width: 40, height: 40)
                                    .overlay(
                                        Circle().strokeBorder(.white, lineWidth: selectedColor == hex ? 2 : 0)
                                    )
                                    .scaleEffect(selectedColor == hex ? 1.1 : 1)
                                    .onTapGesture {
                                        withAnimation(.spring(duration: 0.2)) { selectedColor = hex }
                                    }
                            }
                        }
                        .padding(.horizontal, 20)
                    }

                    if let err = errorMessage {
                        Text(err)
                            .font(.system(size: 13))
                            .foregroundStyle(Color.thukDanger)
                    }

                    Spacer()

                    PrimaryButton(title: editing == nil ? "Add Category" : "Save Changes", isLoading: isLoading) {
                        save()
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                }
            }
            .navigationTitle(editing == nil ? "New Category" : "Edit Category")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.foregroundStyle(Color.thukSecondary)
                }
            }
        }
        .onAppear {
            if let editing {
                name = editing.name
                selectedColor = (editing.color ?? "#6366F1").trimmingCharacters(in: .init(charactersIn: "#"))
            }
        }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { errorMessage = "Please enter a name."; return }
        isLoading = true
        errorMessage = nil
        Task {
            struct Body: Encodable { let name: String; let color: String }
            let body = Body(name: trimmed, color: "#\(selectedColor)")
            if let editing {
                let _: CategoryResponse? = try? await api.request(
                    "/api/categories/\(editing.id)", method: "PUT", body: body
                )
            } else {
                let _: CategoryResponse? = try? await api.request(
                    "/api/categories", method: "POST", body: body
                )
            }
            await onSave()
            isLoading = false
            dismiss()
        }
    }
}
