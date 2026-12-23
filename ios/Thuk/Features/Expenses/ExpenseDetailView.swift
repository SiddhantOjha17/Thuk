import SwiftUI

struct ExpenseDetailView: View {
    let expenseId: UUID
    var viewModel: ExpensesViewModel

    @Environment(\.dismiss) private var dismiss
    @State private var showEdit = false
    @State private var showDeleteConfirm = false

    private var expense: ExpenseResponse? {
        viewModel.expenses.first { $0.id == expenseId }
    }

    var body: some View {
        ZStack {
            Color.thukBG.ignoresSafeArea()

            if let expense {
                ScrollView {
                    VStack(spacing: 24) {
                        header(expense)
                        detailsCard(expense)

                        DestructiveButton(title: "Delete Expense") {
                            showDeleteConfirm = true
                        }
                        .padding(.horizontal, 20)
                    }
                    .padding(.bottom, 32)
                    .padding(.top, 20)
                }
            } else {
                // Deleted from elsewhere (e.g. swipe in the list) while this view was open
                Text("This expense no longer exists.")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.thukSecondary)
            }
        }
        .navigationTitle("Details")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Edit") { showEdit = true }
                    .foregroundStyle(Color.thukAccent)
            }
        }
        .sheet(isPresented: $showEdit) {
            if let expense {
                AddExpenseView(viewModel: viewModel, editingExpense: expense)
            }
        }
        .alert("Delete expense?", isPresented: $showDeleteConfirm) {
            Button("Delete", role: .destructive) {
                if let expense {
                    Task {
                        await viewModel.delete(expense)
                        dismiss()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: viewModel.expenses.count) { _, _ in
            // The expense was deleted elsewhere (e.g. swiped away in the list behind this view)
            if expense == nil { dismiss() }
        }
    }

    private func header(_ expense: ExpenseResponse) -> some View {
        VStack(spacing: 8) {
            CategoryIcon(name: expense.category?.name ?? "Other", hexColor: expense.category?.color, size: 52)
            Text(expense.amount.currencyDisplay(expense.currency))
                .font(.amountDisplay(40))
                .foregroundStyle(.white)
            if let description = expense.description {
                Text(description)
                    .font(.system(size: 15))
                    .foregroundStyle(Color.thukSecondary)
            }
        }
        .padding(.top, 8)
    }

    private func detailsCard(_ expense: ExpenseResponse) -> some View {
        VStack(spacing: 0) {
            detailRow(icon: "tag", label: "Category", value: expense.category?.name ?? "Other")
            Divider().background(Color.thukSurfaceHi).padding(.leading, 52)

            detailRow(icon: "calendar", label: "Date", value: expense.expenseDate.shortDisplay)
            Divider().background(Color.thukSurfaceHi).padding(.leading, 52)

            detailRow(
                icon: "creditcard",
                label: "Payment method",
                value: expense.paymentMethod?.displayName ?? "Not set"
            )
            Divider().background(Color.thukSurfaceHi).padding(.leading, 52)

            detailRow(icon: sourceIcon(expense.sourceType), label: "Added via", value: sourceLabel(expense.sourceType))

            if !expense.tags.isEmpty {
                Divider().background(Color.thukSurfaceHi).padding(.leading, 52)
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "number")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color.thukSecondary)
                        .frame(width: 20)
                    FlowTags(tags: expense.tags)
                    Spacer()
                }
                .padding(16)
            }
        }
        .surfaceCard()
        .padding(.horizontal, 20)
    }

    private func detailRow(icon: String, label: String, value: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.thukSecondary)
                .frame(width: 20)
            Text(label)
                .font(.system(size: 15))
                .foregroundStyle(.white)
            Spacer()
            Text(value)
                .font(.system(size: 15))
                .foregroundStyle(Color.thukSecondary)
        }
        .padding(16)
    }

    private func sourceIcon(_ sourceType: String) -> String {
        switch sourceType {
        case "voice": "mic"
        case "image": "camera"
        default: "keyboard"
        }
    }

    private func sourceLabel(_ sourceType: String) -> String {
        switch sourceType {
        case "voice": "Voice message"
        case "image": "Receipt / screenshot"
        default: "Typed"
        }
    }
}

// MARK: - Tag chips

private struct FlowTags: View {
    let tags: [String]

    var body: some View {
        // Simple wrap using a flexible HStack grid — fine for the small tag
        // counts this app realistically has.
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 70), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(tags, id: \.self) { tag in
                Text(tag)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.thukAccent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.thukAccent.opacity(0.15))
                    .clipShape(Capsule())
            }
        }
    }
}
