// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import SwiftUI

enum Panel: String, CaseIterable, Identifiable {
    case dependencies, storage, diagnostics
    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .dependencies: "Dependencies"
        case .storage: "Storage"
        case .diagnostics: "Diagnostics"
        }
    }

    var symbol: String {
        switch self {
        case .dependencies: "shippingbox"
        case .storage: "internaldrive"
        case .diagnostics: "stethoscope"
        }
    }
}

/// Dependencies, Storage and Diagnostics in one sheet over the art, one tab at a time,
/// so the launcher stays one window.
struct MaintenanceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var panel: Panel
    // Owned here and synced back: a change made through the presenting view's binding
    // reaches the sheet in a separate update, without the animation transaction.
    @State private var tab: Panel

    init(tab: Binding<Panel>) {
        _panel = tab
        _tab = State(initialValue: tab.wrappedValue)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                MaintenanceTabs(selection: $tab, items: Panel.allCases) { item in
                    Label { Text(item.title) } icon: { Image(systemName: item.symbol) }
                }
                .padding(.top, 14)
                .padding(.bottom, 10)
                Group {
                    switch tab {
                    case .dependencies: DependenciesView()
                    case .storage: StorageView()
                    case .diagnostics: DiagnosticsView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onChange(of: tab) { _, value in panel = value }
        .onChange(of: panel) { _, value in tab = value }
        .modifier(RuntimeFlowSheets(active: true))
        // A fixed size, so tabs of different lengths don't resize and shift the sheet.
        .frame(width: 700, height: SettingsView.height(580))
    }
}

/// The window's tabs, Dependencies' categories and the Settings tabs: one glass capsule with
/// the selection lit in a neutral tone inside it.
struct MaintenanceTabs<Item: Hashable, ItemLabel: View>: View {
    @Binding var selection: Item
    let items: [Item]
    var compact = false
    @ViewBuilder let label: (Item) -> ItemLabel
    @Namespace private var namespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.self) { item in
                segment(item)
            }
        }
        .padding(3)
        .launcherGlass(.regular, in: Capsule())
        .fixedSize()
        .frame(maxWidth: .infinity)
    }

    private func segment(_ item: Item) -> some View {
        let selected = item == selection
        return Button {
            withAnimation(.smooth(duration: 0.25)) { selection = item }
        } label: {
            label(item)
                .font(compact ? .callout : .body.weight(.medium))
                .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .padding(.horizontal, compact ? 12 : 16)
                .padding(.vertical, compact ? 5 : 7)
                .background {
                    if selected {
                        Capsule()
                            .fill(.primary.opacity(0.22))
                            .overlay(Capsule().strokeBorder(.primary.opacity(0.12)))
                            .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                            .matchedGeometryEffect(id: "selection", in: namespace)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// A rounded group of rows on the quiet grouped fill.
struct MaintenanceCard: ViewModifier {
    var cornerRadius: CGFloat = 12

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(.background.secondary, in: shape)
            .overlay(shape.strokeBorder(.separator.opacity(0.6)))
    }
}

/// A section title above a card, with an optional control on the trailing side.
struct MaintenanceSection<Content: View, Accessory: View>: View {
    let title: LocalizedStringResource
    var footer: LocalizedStringResource?
    @ViewBuilder let content: Content
    @ViewBuilder var accessory: Accessory

    init(_ title: LocalizedStringResource, footer: LocalizedStringResource? = nil,
        @ViewBuilder content: () -> Content, @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.title = title
        self.footer = footer
        self.content = content()
        self.accessory = accessory()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Spacer()
                accessory
            }
            .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(MaintenanceCard())
            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }
}

extension View {
    func maintenanceCard(cornerRadius: CGFloat = 12) -> some View {
        modifier(MaintenanceCard(cornerRadius: cornerRadius))
    }

}
