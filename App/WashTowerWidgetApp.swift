import SwiftUI

@main
struct WashTowerWidgetApp: App {
    @State private var model = LaundryModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Window("WashTower Widget Settings", id: "settings") {
            SettingsView(model: model)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

struct MenuBarLabel: View {
    let model: LaundryModel
    @AppStorage("showCountdownInMenuBar") private var showCountdown = true
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // Reading model.now re-renders the label as the clock ticks.
        let items = showCountdown ? model.menuBarItems(at: model.now) : []
        Group {
            if items.isEmpty {
                Image(systemName: "washer")
            } else if let image = Self.render(items) {
                Image(nsImage: image)
            } else {
                Text(items.map(\.text).joined(separator: "  ")).monospacedDigit()
            }
        }
        .task {
            // First launch: nothing works until there's a token or a relay, so go straight to Settings.
            if !model.isConnected {
                openWindow(id: "settings")
                NSApp.activate()
            }
        }
    }

    /// The menu bar only draws one image and one text from a label (an image inside a
    /// Text is dropped), so draw icon-and-time pairs into a single template image, which
    /// the menu bar tints for light and dark mode.
    @MainActor static func render(_ items: [LaundryModel.MenuBarItem]) -> NSImage? {
        let content = HStack(spacing: 9) {
            // Two probes can read the same, so key by position.
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 3) {
                    Image(systemName: item.symbol)
                    Text(item.text).monospacedDigit()
                }
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(.black)
        let renderer = ImageRenderer(content: content)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        guard let image = renderer.nsImage else { return nil }
        image.isTemplate = true
        return image
    }
}
