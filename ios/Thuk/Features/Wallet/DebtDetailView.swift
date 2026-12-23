import SwiftUI

/// Shows one person's individual unsettled debts and lets you record a
/// payment (partial or full) against a specific one — unlike Wallet's
/// "Settle all" button, which settles everything with that person at once.
struct DebtDetailView: View {
    let personName: String
    let onChange: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var items: [DebtItemResponse] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var payingDebt: DebtItemResponse?

    private let api = APIClient.shared

    private var owesMe: Bool { items.first?.direction == "owes_me" }
    private var total: Decimal { items.reduce(0) { $0 + $1.amount } }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.thukBG.ignoresSafeArea()

                if isLoading {
                    ProgressView().tint(Color.thukSecondary)
                } else if items.isEmpty {
                    VStack(spacing: 8) {
                        Text("All settled up")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                        Text("No pending debts with \(personName).")
                            .font(.system(size: 14))
                            .foregroundStyle(Color.thukSecondary)
                    }
                } else {
                    List {
                        Section {
                            HStack {
                                Text(owesMe ? "Owes you" : "You owe")
                                    .font(.system(size: 14))
                                    .foregroundStyle(Color.thukSecondary)
                                Spacer()
                                Text(total.currencyDisplay(items.first?.currency ?? "INR"))
                                    .font(.amountLabel(18))
                                    .foregroundStyle(owesMe ? Color.thukSuccess : Color.thukDanger)
                            }
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                        }

                        Section {
                            ForEach(items) { item in
                                Button { payingDebt = item } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(item.description ?? "Debt")
                                                .font(.system(size: 15, weight: .medium))
                                                .foregroundStyle(.white)
                                            Text(item.createdAt.shortDisplay)
                                                .font(.caption)
                                                .foregroundStyle(Color.thukSecondary)
                                        }
                                        Spacer()
                                        Text(item.amount.currencyDisplay(item.currency))
                                            .font(.amountLabel(15))
                                            .foregroundStyle(.white)
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 12))
                                            .foregroundStyle(Color.thukSecondary)
                                    }
                                }
                                .listRowBackground(Color.thukSurface)
                            }
                        } header: {
                            Text("Tap a debt to record a payment")
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle(personName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.foregroundStyle(Color.thukAccent)
                }
            }
        }
        .task { await load() }
        .sheet(item: $payingDebt) { debt in
            PayDebtSheet(debt: debt) {
                await load()
                await onChange()
            }
        }
    }

    private func load() async {
        isLoading = true
        items = (try? await api.request("/api/debts/\(personName)/items")) ?? []
        isLoading = false
    }
}

// MARK: - Payment sheet

private struct PayDebtSheet: View {
    let debt: DebtItemResponse
    let onPaid: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var amountString: String = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    private let api = APIClient.shared

    var body: some View {
        NavigationStack {
            ZStack {
                Color.thukBG.ignoresSafeArea()
                VStack(spacing: 20) {
                    VStack(spacing: 6) {
                        Text(debt.description ?? "Debt")
                            .font(.system(size: 15))
                            .foregroundStyle(Color.thukSecondary)
                        Text("Owed: \(debt.amount.currencyDisplay(debt.currency))")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.thukSecondary)
                    }
                    .padding(.top, 16)

                    VStack(spacing: 6) {
                        Text(amountString.isEmpty ? "0" : amountString)
                            .font(.amountDisplay(48))
                            .foregroundStyle(amountString.isEmpty ? Color.thukSecondary : .white)
                            .contentTransition(.numericText())
                        Text(debt.currency)
                            .font(.system(size: 13))
                            .foregroundStyle(Color.thukSecondary)
                    }

                    AmountPad(amountString: $amountString)
                        .padding(.horizontal, 20)

                    if let err = errorMessage {
                        Text(err)
                            .font(.system(size: 13))
                            .foregroundStyle(Color.thukDanger)
                    }

                    PrimaryButton(title: "Record Payment", isLoading: isLoading) { pay() }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 24)
                }
            }
            .navigationTitle("Record Payment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.foregroundStyle(Color.thukSecondary)
                }
            }
        }
    }

    private func pay() {
        guard let amount = Decimal(string: amountString), amount > 0 else {
            errorMessage = "Enter an amount."
            return
        }
        isLoading = true
        errorMessage = nil
        Task {
            do {
                let body = DebtPayment(amount: amount)
                let _: DebtItemResponse = try await api.request(
                    "/api/debts/items/\(debt.id)/pay", method: "POST", body: body
                )
                await onPaid()
                isLoading = false
                dismiss()
            } catch {
                errorMessage = "Could not record payment."
                isLoading = false
            }
        }
    }
}
