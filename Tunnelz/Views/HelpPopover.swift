import SwiftUI

/// Small "?" icon that explains a setting in a popover, on hover or click.
struct HelpPopover: View {
    let text: LocalizedStringKey
    @State private var isPresented = false

    init(_ text: LocalizedStringKey) {
        self.text = text
    }

    var body: some View {
        Button { isPresented.toggle() } label: {
            Image(systemName: "questionmark.circle")
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Help")
        .onHover { isPresented = $0 }
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 280, alignment: .leading)
                .padding(12)
        }
    }
}
