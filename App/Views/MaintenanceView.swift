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

/// Where the maintenance window uses Liquid Glass. Each part can be switched on its own
/// while the look is being settled; Release builds use all of them.
struct MaintenanceGlass: OptionSet {
    let rawValue: Int
    static let buttons = MaintenanceGlass(rawValue: 1 << 0)
    static let cards = MaintenanceGlass(rawValue: 1 << 1)
    static let tabs = MaintenanceGlass(rawValue: 1 << 2)
    static let all: MaintenanceGlass = [.buttons, .cards, .tabs]
}

extension EnvironmentValues {
    @Entry var maintenanceGlass: MaintenanceGlass = []
}

/// Dependencies, Storage and Diagnostics in one sheet over the art, one tab at a time,
/// so the launcher stays one window.
struct MaintenanceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var tab: Panel
    #if DEBUG
    @AppStorage("maintenanceGlass") private var glassValue = MaintenanceGlass.all.rawValue
    private var glass: MaintenanceGlass { MaintenanceGlass(rawValue: glassValue) }
    #else
    private let glass = MaintenanceGlass.all
    #endif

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
                #if DEBUG
                ToolbarItem(placement: .cancellationAction) { glassMenu }
                #endif
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .maintenanceButtons()
        .environment(\.maintenanceGlass, glass)
        .modifier(RuntimeFlowSheets(active: true))
        .frame(minWidth: 640, idealWidth: 700, minHeight: 360, idealHeight: 580)
    }

    #if DEBUG
    /// Debug builds only, for comparing the glass variants side by side. Not localized.
    private var glassMenu: some View {
        Menu {
            Toggle(isOn: binding(.buttons)) { Text(verbatim: "Buttons") }
            Toggle(isOn: binding(.cards)) { Text(verbatim: "Cards") }
            Toggle(isOn: binding(.tabs)) { Text(verbatim: "Tabs") }
        } label: {
            Label { Text(verbatim: "Glass") } icon: { Image(systemName: "sparkles") }
        }
        .fixedSize()
    }

    private func binding(_ part: MaintenanceGlass) -> Binding<Bool> {
        Binding(get: { glass.contains(part) }, set: { on in
            var value = glass
            if on { value.insert(part) } else { value.remove(part) }
            glassValue = value.rawValue
        })
    }
    #endif
}

/// The window's tabs, and Dependencies' categories. With glass they sit in one glass capsule
/// with the selection lit inside it; without, a standard segmented control.
struct MaintenanceTabs<Item: Hashable, ItemLabel: View>: View {
    @Environment(\.maintenanceGlass) private var glass
    @Binding var selection: Item
    let items: [Item]
    var compact = false
    @ViewBuilder let label: (Item) -> ItemLabel
    @Namespace private var namespace

    var body: some View {
        Group {
            if glass.contains(.tabs) {
                HStack(spacing: 2) {
                    ForEach(items, id: \.self) { item in
                        segment(item)
                    }
                }
                .padding(3)
                .launcherGlass(.regular, in: Capsule())
            } else {
                Picker(selection: $selection) {
                    ForEach(items, id: \.self) { item in
                        label(item).tag(item)
                    }
                } label: {
                    EmptyView()
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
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
                            .fill(.tint.opacity(0.35))
                            .matchedGeometryEffect(id: "selection", in: namespace)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// A rounded group of rows: glass when cards use glass, otherwise the quiet grouped fill.
struct MaintenanceCard: ViewModifier {
    @Environment(\.maintenanceGlass) private var glass
    var cornerRadius: CGFloat = 12

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if glass.contains(.cards) {
            content.launcherGlass(.regular, in: shape)
        } else {
            content
                .background(.background.secondary, in: shape)
                .overlay(shape.strokeBorder(.separator.opacity(0.6)))
        }
    }
}

private struct MaintenanceButtons: ViewModifier {
    @Environment(\.maintenanceGlass) private var glass
    let prominent: Bool

    func body(content: Content) -> some View {
        if glass.contains(.buttons) {
            content.launcherGlassButton(prominent: prominent)
        } else if prominent {
            content.buttonStyle(.borderedProminent)
        } else {
            content
        }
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

    /// Glass buttons for everything inside, unless a control sets its own style.
    func maintenanceButtons() -> some View {
        modifier(MaintenanceButtons(prominent: false))
    }

    /// The one emphasized action on a card.
    func maintenanceProminentButton() -> some View {
        modifier(MaintenanceButtons(prominent: true))
    }
}
