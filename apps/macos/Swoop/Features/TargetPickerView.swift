import SwiftUI
import SwoopKit

/// Lists eligible windows. The window that was frontmost before Swoop opened is
/// preselected, but the user always confirms the target explicitly.
///
/// With a ``TargetHandoff`` it switches an open session: the current window is
/// marked and cannot be chosen, and the unsent request goes along only if the
/// user turns that on.
struct TargetPickerView: View {
    let windows: [WindowDescriptor]
    let suggestion: WindowDescriptor?
    /// Why the previous session ended on its own, if it did.
    let notice: String?
    let onCancel: () -> Void
    /// The chosen window and, when switching, the request to carry ("" for none).
    let onSelect: (WindowDescriptor, String) -> Void

    @State private var selection: CGWindowID?
    @State private var handoff: TargetHandoff?

    init(windows: [WindowDescriptor], suggestion: WindowDescriptor?, notice: String? = nil, handoff: TargetHandoff? = nil,
         onCancel: @escaping () -> Void, onSelect: @escaping (WindowDescriptor, String) -> Void) {
        self.windows = windows
        self.notice = notice
        self.onCancel = onCancel
        self.onSelect = onSelect
        // The current window is never suggested as the new one.
        let suggestion = suggestion.flatMap { handoff?.isCurrent($0) == true ? nil : $0 }
        self.suggestion = suggestion
        _selection = State(initialValue: suggestion?.windowNumber)
        _handoff = State(initialValue: handoff)
    }

    private var selectedWindow: WindowDescriptor? {
        guard let window = windows.first(where: { $0.windowNumber == selection }) else { return nil }
        return handoff?.canSelect(window) == false ? nil : window
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let notice {
                Label(notice, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let handoff {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Switch to another window").font(.headline)
                    Text("Swoop keeps working with \(handoff.currentName) until you choose. Switching ends that session and starts a new one in Guide.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Which window should Swoop work with?")
                    .font(.headline)
            }
            if windows.isEmpty {
                ContentUnavailableView("No eligible windows", systemImage: "macwindow", description: Text("Open the app you want help with, then choose Start again."))
            } else {
                List(windows, selection: $selection) { window in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(window.displayName).lineLimit(1)
                        HStack(spacing: 6) {
                            Text("\(Int(window.bounds.width)) × \(Int(window.bounds.height)) pt")
                            if handoff?.isCurrent(window) == true {
                                Text("· Current session")
                            } else if window.windowNumber == suggestion?.windowNumber {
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
            if handoff?.hasDraft == true {
                draftSection
            }
            HStack {
                Spacer()
                Button(handoff == nil ? "Cancel" : "Keep Current Window", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(handoff == nil ? "Use This Window" : "Switch to This Window") {
                    if let window = selectedWindow { onSelect(window, handoff?.carriedDraft ?? "") }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selectedWindow == nil)
            }
        }
        .padding()
        .frame(minWidth: 420, minHeight: 320)
    }

    /// Off by default. The text stays editable and is never sent on its own.
    @ViewBuilder private var draftSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Bring my unsent request to the new window", isOn: Binding(
                get: { handoff?.carriesDraft ?? false },
                set: { handoff?.carriesDraft = $0 }
            ))
            if handoff?.carriesDraft == true {
                TextField("Request", text: Binding(
                    get: { handoff?.draft ?? "" },
                    set: { handoff?.draft = $0 }
                ), axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Request to bring")
                Text("It appears in the new session for you to review and send. Nothing is sent when you switch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
