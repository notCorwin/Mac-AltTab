import SwiftUI

/// Layout shared by compact macOS settings windows. The app supplies all
/// labels, bindings and actions, including how a window returns to the background.
@MainActor
public enum SettingsPanel {
    public static let width: CGFloat = 540
    private static let inset: CGFloat = 14

    public static func section<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0, content: content).settingsCardSurface()
    }

    public static var divider: some View { Divider().padding(.leading, inset) }

    public static func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            Text(title).fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 8)
            control()
        }
        .padding(.horizontal, inset)
        .padding(.vertical, 10)
    }

    public static func toggle(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .padding(.horizontal, inset)
        .padding(.vertical, 10)
    }

    public static func warning<Actions: View>(_ message: String, @ViewBuilder actions: () -> Actions) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            actions()
        }
        .padding(.horizontal, inset)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.12), in: shape)
        .overlay(shape.strokeBorder(Color.orange.opacity(0.28), lineWidth: 1))
    }

    @ViewBuilder
    public static func noticeRow(_ text: String, color: Color, icon: String? = nil) -> some View {
        divider
        HStack(spacing: 8) {
            if let icon { Image(systemName: icon).foregroundStyle(color) }
            Text(text)
                .foregroundStyle(color)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .padding(.horizontal, inset)
        .padding(.vertical, 8)
    }

    public static func footer<Actions: View>(@ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 12, content: actions)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
    }
}

public extension View {
    func settingsCardSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return background(Color(nsColor: .controlBackgroundColor), in: shape)
            .overlay(shape.strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1))
    }
}
