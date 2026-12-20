import SwiftUI
import UIKit

final class LCTransparentPanelController: UIViewController {
    private let hosting: UIHostingController<AnyView>
    private let dimView = UIView()

    init(rootView: AnyView) {
        hosting = UIHostingController(rootView: rootView)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setContent(_ view: AnyView) {
        hosting.rootView = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        dimView.backgroundColor = UIColor.black.withAlphaComponent(0.18)
        dimView.frame = view.bounds
        dimView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dimView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(backgroundTapped)))
        view.addSubview(dimView)

        addChild(hosting)
        hosting.view.backgroundColor = .clear
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            hosting.view.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            hosting.view.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.86)
        ])
        hosting.didMove(toParent: self)
    }

    @objc private func backgroundTapped() {
        LCTransparentPanel.dismiss()
    }
}

enum LCTransparentPanel {
    static private(set) weak var current: LCTransparentPanelController?

    static func present<Content: View>(_ content: Content) {
        guard let top = topViewController() else { return }
        if let existing = current {
            existing.dismiss(animated: false)
            current = nil
        }
        let host = LCTransparentPanelController(rootView: AnyView(content))
        current = host
        top.present(host, animated: true)
    }

    static func dismiss() {
        current?.dismiss(animated: true)
        current = nil
    }

    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow })
        var vc = window?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }
}

struct LCJITEnablerPanel: View {
    let selected: JITEnablerType
    let onPick: (JITEnablerType) -> Void
    @AppStorage("LCPopupFogPercent", store: LCUtils.appGroupUserDefault) private var fogPercent: Double = 15

    private var types: [JITEnablerType] { JITEnablerType.allCases }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(types.enumerated()), id: \.offset) { item in
                Button {
                    onPick(item.element)
                    LCTransparentPanel.dismiss()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 16)
                            .opacity(item.element == selected ? 1 : 0)
                        Text(item.element.displayName)
                            .font(.system(size: 16))
                            .multilineTextAlignment(.leading)
                            .foregroundStyle(.primary)
                            .lcTextHalo()
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if item.offset < types.count - 1 {
                    Divider().opacity(0.25).padding(.leading, 16)
                }
            }
        }
        .frame(width: 300)
        .background(
            ZStack {
                if LCGlass.enabled {
                    LCGlassBackground(cornerRadius: 16, showBorder: true)
                } else {
                    Color.white.opacity(min(max(fogPercent, 0), 80) / 100.0)
                }
            }
        )
    }
}
