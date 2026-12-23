import SwiftUI

/// The review card for imported (or uncategorised) expenses, shown in the chat.
struct ImportCardView: View {
    let card: ImportResult
    let viewModel: ChatViewModel

    @State private var showAdded = false
    @State private var showSkipped = false
    @State private var editingRow: Int?
    @State private var newCategoryRow: ImportRow?
    @State private var newCategoryName = ""

    private var unsure: [ImportRow] { card.rows.filter { $0.status == "saved" && $0.needsCategory } }
    private var added: [ImportRow] { card.rows.filter { $0.status == "saved" && !$0.needsCategory } }
    private var skipped: [ImportRow] { card.rows.filter { $0.status == "skipped" } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            ForEach(unsure) { row in
                VStack(alignment: .leading, spacing: 8) {
                    rowLine(row)
                    chips(for: row)
                }
                .padding(10)
                .background(Color.thukSurfaceHi)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if !added.isEmpty {
                disclosure("Added (\(added.count))", isOpen: $showAdded)
                if showAdded {
                    ForEach(added) { row in
                        VStack(alignment: .leading, spacing: 8) {
                            rowLine(row)
                                .contentShape(Rectangle())
                                .onTapGesture { editingRow = editingRow == row.rowId ? nil : row.rowId }
                            if editingRow == row.rowId { chips(for: row) }
                        }
                    }
                }
            }

            if !skipped.isEmpty {
                disclosure("Skipped (\(skipped.count))", isOpen: $showSkipped)
                if showSkipped {
                    ForEach(skipped) { row in skippedLine(row) }
                }
            }
        }
        .padding(14)
        .background(Color.thukSurface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        // Nothing needs attention: open the list so the result is visible.
        .onAppear { if unsure.isEmpty && added.count <= 5 { showAdded = true } }
        .alert("New category", isPresented: Binding(
            get: { newCategoryRow != nil },
            set: { if !$0 { newCategoryRow = nil } }
        )) {
            TextField("Name", text: $newCategoryName)
            Button("Add") {
                let name = newCategoryName.trimmingCharacters(in: .whitespaces)
                if let row = newCategoryRow, !name.isEmpty {
                    Task { await viewModel.createCategory(named: name, for: row, in: card) }
                }
                newCategoryName = ""
            }
            Button("Cancel", role: .cancel) { newCategoryName = "" }
        }
    }

    // MARK: - Pieces

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(summary)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
            Spacer()
            Button("Done") { Task { await viewModel.dismiss(card) } }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.thukAccent)
        }
    }

    private var summary: String {
        var parts = ["\(unsure.count + added.count) added"]
        if !unsure.isEmpty { parts.append("\(unsure.count) \(unsure.count == 1 ? "needs" : "need") a category") }
        if !skipped.isEmpty { parts.append("\(skipped.count) skipped") }
        return parts.joined(separator: " · ")
    }

    private func rowLine(_ row: ImportRow) -> some View {
        HStack(spacing: 10) {
            CategoryIcon(name: row.category?.name ?? "Other", hexColor: row.category?.color, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.merchant ?? "Unknown")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text([row.expenseDate.shortDisplay, row.category?.name].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(Color.thukSecondary)
            }
            Spacer()
            Text(amountText(row))
                .font(.amountLabel(15))
                .foregroundStyle(.white)
            if let expenseId = row.expenseId {
                Button {
                    Task { await viewModel.remove(expenseId: expenseId, from: card) }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.thukSecondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove")
            }
        }
    }

    private func chips(for row: ImportRow) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(orderedCategories(for: row)) { category in
                    let highlighted = category.id == (row.category?.id ?? row.suggestedCategoryId)
                    chip(category.name, highlighted: highlighted) {
                        editingRow = nil
                        Task { await viewModel.setCategory(category.id, for: row, in: card) }
                    }
                }
                chip("+ New", highlighted: false) { newCategoryRow = row }
            }
        }
    }

    /// The suggestion (last used for this person) goes first.
    private func orderedCategories(for row: ImportRow) -> [CategoryResponse] {
        viewModel.categories.filter { $0.id == row.suggestedCategoryId }
            + viewModel.categories.filter { $0.id != row.suggestedCategoryId }
    }

    private func chip(_ title: String, highlighted: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(highlighted ? Color.thukAccent : Color.thukBG, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func disclosure(_ title: String, isOpen: Binding<Bool>) -> some View {
        Button {
            withAnimation { isOpen.wrappedValue.toggle() }
        } label: {
            HStack {
                Text(title).font(.sectionHeader)
                Image(systemName: isOpen.wrappedValue ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(Color.thukSecondary)
        }
        .buttonStyle(.plain)
    }

    private func skippedLine(_ row: ImportRow) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.merchant ?? "Unknown")
                    .font(.system(size: 14))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("\(row.expenseDate.shortDisplay) · \(row.skipDescription)")
                    .font(.caption)
                    .foregroundStyle(Color.thukSecondary)
            }
            Spacer()
            Text(amountText(row))
                .font(.amountLabel(14))
                .foregroundStyle(Color.thukSecondary)
            if row.amount != nil {
                Button("Add anyway") { Task { await viewModel.addAnyway(row, in: card) } }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.thukAccent)
                    .buttonStyle(.plain)
            }
        }
    }

    /// Exact to the paisa, unlike `currencyDisplay`, so rows can be checked against the screenshot.
    private func amountText(_ row: ImportRow) -> String {
        guard let amount = row.amount else { return "—" }
        let fmt = NumberFormatter()
        fmt.numberStyle = .currency
        fmt.locale = Locale(identifier: row.currency == "INR" ? "en_IN" : Locale.current.identifier)
        fmt.currencyCode = row.currency
        var value = amount
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, 0, .plain)
        fmt.minimumFractionDigits = rounded == amount ? 0 : 2
        fmt.maximumFractionDigits = 2
        return fmt.string(from: amount as NSDecimalNumber) ?? "\(row.currency) \(amount)"
    }
}
