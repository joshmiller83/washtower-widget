import SwiftUI

/// Something that goes on the grill, for the icon picker.
struct FoodPreset: Identifiable, Hashable {
    var icon: String
    var name: String
    var id: String { name }

    static let all: [FoodPreset] = [
        .init(icon: "🦃", name: "Turkey"), .init(icon: "🍗", name: "Chicken"), .init(icon: "🥩", name: "Steak"),
        .init(icon: "🍔", name: "Burgers"), .init(icon: "🍖", name: "Ribs"), .init(icon: "🐖", name: "Pork"),
        .init(icon: "🐄", name: "Brisket"), .init(icon: "🥓", name: "Bacon"), .init(icon: "🌭", name: "Sausage"),
        .init(icon: "🐑", name: "Lamb"), .init(icon: "🦆", name: "Duck"), .init(icon: "🦌", name: "Venison"),
        .init(icon: "🐟", name: "Fish"), .init(icon: "🦐", name: "Shrimp"), .init(icon: "🦞", name: "Lobster"),
        .init(icon: "🌽", name: "Corn"), .init(icon: "🥔", name: "Potatoes"), .init(icon: "🫑", name: "Veggies"),
        .init(icon: "🍕", name: "Pizza"), .init(icon: "🍞", name: "Bread"), .init(icon: "🔥", name: "Grill"),
    ]
}

/// Rename a drum and, for a probe, pick what it's stuck in. Picking a food also names
/// the probe after it unless you've typed a name of your own.
struct LabelEditor: View {
    let drum: LaundryActivityState.Drum
    /// Called with the new name and icon; nil for both means "back to the default".
    let save: (String?, String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var icon: String?
    @FocusState private var nameFocused: Bool

    init(drum: LaundryActivityState.Drum, save: @escaping (String?, String?) -> Void) {
        self.drum = drum
        self.save = save
        _name = State(initialValue: drum.name)
        _icon = State(initialValue: drum.icon)
    }

    /// A name nobody typed: the relay's default, or one a preset filled in.
    private var nameIsAutomatic: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed == drum.name && drum.icon == nil
            || FoodPreset.all.contains { $0.name == trimmed }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    HStack {
                        if let icon { Text(icon).font(.title2) }
                        TextField("Name", text: $name)
                            .focused($nameFocused)
                            .submitLabel(.done)
                            .onSubmit(commit)
                    }
                }
                if drum.kind == .probe {
                    Section("What's cooking") {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 8)], spacing: 8) {
                            ForEach(FoodPreset.all) { preset in
                                Button { pick(preset) } label: {
                                    VStack(spacing: 2) {
                                        Text(preset.icon).font(.largeTitle)
                                        Text(preset.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(icon == preset.icon ? Color.accentColor.opacity(0.2) : .clear,
                                                in: RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                if drum.icon != nil || drum.kind == .probe {
                    Section {
                        Button("Reset Name and Icon", role: .destructive) {
                            save(nil, nil)
                            dismiss()
                        }
                    } footer: {
                        if drum.kind == .probe {
                            Text("A probe goes back to its number by itself once the thermometer has been off for six hours.")
                        }
                    }
                }
            }
            .navigationTitle(drum.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: commit) }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func pick(_ preset: FoodPreset) {
        if nameIsAutomatic { name = preset.name }
        icon = icon == preset.icon && !nameIsAutomatic ? nil : preset.icon
    }

    private func commit() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        save(trimmed.isEmpty ? nil : String(trimmed.prefix(40)), icon)
        dismiss()
    }
}
