import SwiftUI

/// Monochrome Western blot band silhouette used in the app icon, welcome screen, and store offer.
struct WBMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let unit = min(rect.width, rect.height)
        let originX = rect.midX - unit / 2
        let originY = rect.midY - unit / 2

        // Three-row asymmetric Western blot bands on a normalized 1000x1000 grid.
        let bands: [(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat)] = [
            // Row 1: wide band left, short band right
            (150, 210, 420, 136),
            (640, 210, 210, 136),
            // Row 2: short band left, wide band right
            (150, 432, 224, 136),
            (444, 432, 406, 136),
            // Row 3: wide band left, short band right
            (150, 654, 420, 136),
            (640, 654, 210, 136),
        ]

        for band in bands {
            let r = CGRect(
                x: originX + band.x / 1000 * unit,
                y: originY + band.y / 1000 * unit,
                width: band.w / 1000 * unit,
                height: band.h / 1000 * unit
            )
            let radius = r.height / 2
            path.addRoundedRect(in: r, cornerSize: CGSize(width: radius, height: radius))
        }
        return path
    }
}

struct BrandHeader: View {
    let subtitle: String

    var body: some View {
        VStack(spacing: 8) {
            WBMark()
                .fill(.primary)
                .frame(width: 76, height: 76)
                .padding(.bottom, 6)
                .accessibilityHidden(true)
            Text("Magic WB")
                .font(.title.bold())
            Text(subtitle)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
    }
}

private struct WorkspaceSurfaceModifier: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        content
            .background(.background.secondary, in: shape)
            .overlay {
                if contrast == .increased {
                    shape.strokeBorder(.secondary).allowsHitTesting(false)
                }
            }
    }
}

private struct WorkspaceHUDModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .background {
                if solid {
                    Capsule().fill(.background.secondary)
                } else {
                    Capsule().fill(.regularMaterial)
                }
            }
            .overlay(
                Capsule()
                    .strokeBorder(.primary.opacity(contrast == .increased ? 0.5 : 0.08))
                    .allowsHitTesting(false)
            )
            .shadow(color: .black.opacity(0.08), radius: 5, y: 2)
    }
}

extension View {
    func workspaceSurface() -> some View { modifier(WorkspaceSurfaceModifier()) }
    func workspaceHUD() -> some View { modifier(WorkspaceHUDModifier()) }
}

struct WorkspaceCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .workspaceSurface()
    }
}

struct CapsuleAction: View {
    let title: String
    let symbol: String?
    let primary: Bool
    let role: ButtonRole?
    let action: () -> Void

    init(
        _ title: String,
        systemImage: String? = nil,
        primary: Bool = false,
        role: ButtonRole? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.symbol = systemImage
        self.primary = primary
        self.role = role
        self.action = action
    }

    private var button: some View {
        Button(role: role, action: action) {
            HStack(spacing: 6) {
                if let symbol {
                    Image(systemName: symbol).accessibilityHidden(true)
                }
                Text(title)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonBorderShape(.capsule)
    }

    var body: some View {
        if primary {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}

struct SwitchRow: View {
    let title: String
    @Binding var isOn: Bool

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        _isOn = isOn
    }

    var body: some View {
        HStack {
            Text(title).accessibilityHidden(true)
            Spacer()
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(.green)
        }
    }
}
