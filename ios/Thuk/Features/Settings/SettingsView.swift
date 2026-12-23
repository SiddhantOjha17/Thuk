import SwiftUI

struct SettingsView: View {
    @Environment(APIClient.self) private var api
    @Environment(\.dismiss) private var dismiss
    @State private var showSignOutConfirm = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.thukBG.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 20) {
                        profileSection

                        VStack(spacing: 0) {
                            NavigationLink {
                                CategoryManagementView()
                            } label: {
                                settingsRow(icon: "tag", title: "Manage Categories")
                            }
                            Divider().background(Color.thukSurfaceHi).padding(.leading, 52)

                            NavigationLink {
                                RecurringExpensesView()
                            } label: {
                                settingsRow(icon: "arrow.triangle.2.circlepath", title: "Recurring Expenses")
                            }
                        }
                        .surfaceCard()
                        .padding(.horizontal, 20)

                        Button {
                            showSignOutConfirm = true
                        } label: {
                            Text("Sign out")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Color.thukDanger)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                                .background(Color.thukSurface)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                    }
                    .padding(.bottom, 32)
                    .padding(.top, 8)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(Color.thukAccent)
                }
            }
        }
        .confirmationDialog("Sign out?", isPresented: $showSignOutConfirm) {
            Button("Sign out", role: .destructive) {
                api.logout()
                dismiss()
            }
        }
    }

    private var profileSection: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle().fill(Color.thukAccent.opacity(0.15)).frame(width: 64, height: 64)
                Text(String(api.currentUserName.prefix(1)).uppercased())
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Color.thukAccent)
            }
            VStack(spacing: 2) {
                Text(api.currentUserName)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                Text(api.currentUserEmail)
                    .font(.system(size: 13))
                    .foregroundStyle(Color.thukSecondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
    }

    private func settingsRow(icon: String, title: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.thukAccent)
                .frame(width: 24)
            Text(title)
                .font(.system(size: 15))
                .foregroundStyle(.white)
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 13))
                .foregroundStyle(Color.thukSecondary)
        }
        .padding(16)
    }
}
