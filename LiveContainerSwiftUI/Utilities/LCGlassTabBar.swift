import SwiftUI

struct LCHideTabBar: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.toolbar(.hidden, for: .tabBar)
        } else {
            content
        }
    }
}

struct LCGlassTabBar: View {
    @Binding var selection: LCTabIdentifier
    let showSources: Bool
    let showTweaks: Bool
    let sourceBadge: Int

    var body: some View {
        HStack(spacing: 2) {
            if showSources {
                item(.sources, "lc.tabView.sources".loc, "books.vertical", badge: sourceBadge)
            }
            item(.apps, "lc.tabView.apps".loc, "square.stack.3d.up.fill")
            if showTweaks {
                item(.tweaks, "lc.tabView.tweaks".loc, "wrench.and.screwdriver")
            }
            item(.settings, "lc.tabView.settings".loc, "gearshape.fill")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(LCGlassBackground(shape: .capsule).shadow(color: .black.opacity(0.14), radius: 14, x: 0, y: 6))
        .padding(.bottom, 2)
    }

    @ViewBuilder
    private func item(_ tab: LCTabIdentifier, _ title: String, _ icon: String, badge: Int = 0) -> some View {
        let selected = selection == tab
        Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                selection = tab
            }
        } label: {
            HStack(spacing: 5) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: selected ? .semibold : .regular))
                    if badge > 0 {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 6, height: 6)
                            .offset(x: 5, y: -2)
                    }
                }
                Text(title)
                    .font(.system(size: 14, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(0.9))
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}