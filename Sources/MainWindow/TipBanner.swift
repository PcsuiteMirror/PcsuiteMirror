import SwiftUI
import AppKit

/// A compact inline tip. Long explanations, recovery steps and raw error strings
/// go in `details`, which stays collapsed until the user asks for it.
struct TipBanner: View {
    enum Kind {
        case info, success, warning, error

        var symbol: String {
            switch self {
            case .info: return "info.circle.fill"
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .error: return "xmark.octagon.fill"
            }
        }

        var color: Color {
            switch self {
            case .info: return .accentColor
            case .success: return .green
            case .warning: return .orange
            case .error: return .red
            }
        }
    }

    let message: String
    var details: String = ""
    var kind: Kind = .info
    var defaultExpanded = false

    @State private var expanded = false
    @State private var copied = false

    init(_ message: String, details: String = "", kind: Kind = .info, defaultExpanded: Bool = false) {
        self.message = message
        self.details = details
        self.kind = kind
        self.defaultExpanded = defaultExpanded
        _expanded = State(initialValue: defaultExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: kind.symbol)
                    .foregroundStyle(kind.color)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !details.isEmpty {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
                    } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(expanded ? L("Hide details") : L("Show details"))
                    .accessibilityLabel(expanded ? L("Hide details") : L("Show details"))
                }
            }
            if expanded, !details.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(details)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button(copied ? L("Copied") : L("Copy details")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(details, forType: .string)
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.leading, 24)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(kind.color.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(kind.color.opacity(0.18), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}

extension View {
    /// Puts a TipBanner inside a Form section without double card backgrounds.
    func tipFormRow() -> some View {
        listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
    }
}
