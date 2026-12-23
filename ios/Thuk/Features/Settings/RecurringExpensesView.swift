import SwiftUI

struct RecurringExpensesView: View {
    @State private var items: [RecurringExpenseResponse] = []
    @State private var isLoading = true
    @State private var showAdd = false
    @State private var errorMessage: String?

    private let api = APIClient.shared

    var body: some View {
        ZStack {
            Color.thukBG.ignoresSafeArea()

            if isLoading {
                ProgressView().tint(Color.thukSecondary)
            } else if items.isEmpty {
                VStack(spacing: 8) {
                    Text("No recurring expenses")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("Rent, subscriptions, EMIs — set them once and Thuk logs them automatically.")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.thukSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
            } else {
                List {
                    ForEach(items) { item in
                        HStack(spacing: 12) {
                            CategoryIcon(name: item.category?.name ?? "Other", hexColor: item.category?.color)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.description)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(.white)
                                Text("\(item.cadence.displayName) · next on \(item.nextRunDate.shortDisplay)")
                                    .font(.caption)
                                    .foregroundStyle(Color.thukSecondary)
                            }
                            Spacer()
                            Text(item.amount.currencyDisplay(item.currency))
                                .font(.amountLabel(15))
                                .foregroundStyle(.white)
                        }
                        .listRowBackground(Color.thukSurface)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                Task { await stop(item) }
                            } label: {
                                Label("Stop", systemImage: "xmark.circle")
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .navigationTitle("Recurring")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showAdd = true } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                }
                .tint(Color.thukAccent)
            }
        }
        .task { await load() }
        .sheet(isPresented: $showAdd) {
            AddRecurringExpenseView { await load() }
        }
    }

    private func load() async {
        isLoading = true
        items = (try? await api.request("/api/recurring")) ?? []
        isLoading = false
    }

    private func stop(_ item: RecurringExpenseResponse) async {
        do {
            try await api.requestNoBody("/api/recurring/\(item.id)", method: "DELETE")
            items.removeAll { $0.id == item.id }
        } catch {
            errorMessage = "Could not stop this recurring expense."
        }
    }
}

// MARK: - Add sheet

private struct AddRecurringExpenseView: View {
    let onSave: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var amountString = ""
    @State private var description = ""
    @State private var cadence: RecurringCadence = .monthly
    @State private var isLoading = false
    @State private var errorMessage: String?
    private let api = APIClient.shared

    var body: some View {
        NavigationStack {
            ZStack {
                Color.thukBG.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 24) {
                        VStack(spacing: 4) {
                            Text(amountString.isEmpty ? "0" : amountString)
                                .font(.amountDisplay(48))
                                .foregroundStyle(amountString.isEmpty ? Color.thukSecondary : .white)
                                .contentTransition(.numericText())
                            Text("INR")
                                .font(.system(size: 13))
                                .foregroundStyle(Color.thukSecondary)
                        }
                        .padding(.top, 16)

                        AmountPad(amountString: $amountString)
                            .padding(.horizontal, 20)

                        VStack(spacing: 12) {
                            HStack(spacing: 12) {
                                Image(systemName: "text.alignleft")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(Color.thukSecondary)
                                    .frame(width: 20)
                                TextField("What's this for? (e.g. Netflix)", text: $description)
                                    .font(.system(size: 16))
                                    .foregroundStyle(.white)
                            }
                            .padding(16)
                            .background(Color.thukSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                            HStack(spacing: 8) {
                                ForEach(RecurringCadence.allCases) { c in
                                    Button {
                                        cadence = c
                                    } label: {
                                        Text(c.displayName)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(cadence == c ? .white : Color.thukSecondary)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 10)
                                            .background(cadence == c ? Color.thukAccent : Color.thukSurface)
                                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.horizontal, 20)

                        if let err = errorMessage {
                            Text(err)
                                .font(.system(size: 13))
                                .foregroundStyle(Color.thukDanger)
                        }

                        PrimaryButton(title: "Add Recurring Expense", isLoading: isLoading) { save() }
                            .padding(.horizontal, 20)
                            .padding(.bottom, 24)
                    }
                }
            }
            .navigationTitle("New Recurring Expense")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.foregroundStyle(Color.thukSecondary)
                }
            }
        }
    }

    private func save() {
        guard let amount = Decimal(string: amountString), amount > 0 else {
            errorMessage = "Please enter an amount."
            return
        }
        let trimmedDescription = description.trimmingCharacters(in: .whitespaces)
        guard !trimmedDescription.isEmpty else {
            errorMessage = "Please enter what this is for."
            return
        }
        isLoading = true
        errorMessage = nil
        Task {
            do {
                let body = RecurringExpenseCreate(
                    amount: amount, currency: "INR", description: trimmedDescription, cadence: cadence
                )
                let _: RecurringExpenseResponse = try await api.request(
                    "/api/recurring", method: "POST", body: body
                )
                await onSave()
                isLoading = false
                dismiss()
            } catch {
                errorMessage = "Could not save. Try again."
                isLoading = false
            }
        }
    }
}
