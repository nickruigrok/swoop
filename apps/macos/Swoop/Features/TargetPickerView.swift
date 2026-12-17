import SwiftUI
import SwoopKit

/// Lists eligible windows. The window that was frontmost before Swoop opened is
/// preselected, but the user always confirms the target explicitly.
struct TargetPickerView: View {
    let windows: [WindowDescriptor]
    let suggestion: WindowDescriptor?
    /// Why the previous session ended on its own, if it did.
    let notice: String?
    let onCancel: () -> Void
    let onSelect: (WindowDescriptor) -> Void

    @State private var selection: CGWindowID?

    init(windows: [WindowDescriptor], suggestion: WindowDescriptor?, notice: String? = nil,
         onCancel: @escaping () -> Void, onSelect: @escaping (WindowDescriptor) -> Void) {
        self.windows = windows
        self.suggestion = suggestion
        self.notice = notice
        self.onCancel = onCancel
        self.onSelect = onSelect
        _selection = State(initialValue: suggestion?.windowNumber)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let notice {
                Label(notice, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("Which window should Swoop work with?")
                .font(.headline)
            if windows.isEmpty {
                ContentUnavailableView("No eligible windows", systemImage: "macwindow", description: Text("Open the app you want help with, then choose Start again."))
            } else {
                List(windows, selection: $selection) { window in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(window.displayName).lineLimit(1)
                        HStack(spacing: 6) {
                            Text("\(Int(window.bounds.width)) × \(Int(window.bounds.height)) pt")
                            if window.windowNumber == suggestion?.windowNumber {
                                Text("· Frontmost before Swoop opened")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .tag(window.windowNumber)
                    .accessibilityElement(children: .combine)
                }
                if windows.allSatisfy({ $0.title == nil }) {
                    Text("Window titles appear after you allow Screen Recording. The list never leaves this Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Use This Window") {
                    if let window = windows.first(where: { $0.windowNumber == selection }) { onSelect(window) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil)
            }
        }
        .padding()
        .frame(minWidth: 420, minHeight: 320)
    }
}
