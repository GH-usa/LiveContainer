//
//  ShortcutSettingsView.swift
//  LiveContainerSwiftUI
//
//  A built-in shortcut's settings page, in place of a
//  guest's: the app it opens, whether that app is
//  installed, opening it, and removing the shortcut. The
//  signing and tweak rows a guest's page has don't apply.
//

import SwiftUI

struct ShortcutSettingsView: View {
    @ObservedObject var model: LCAppModel

    @Environment(HomeScreenModel.self) private var home
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            SettingsPageHeader(app: model)

            if let definition = model.appInfo.shortcutDefinition {
                Section {
                    row("zc.shortcut.targetApp".loc, value: definition.displayName)
                    row("lc.appSettings.bundleId".loc, value: definition.targetBundleID)
                    row("zc.shortcut.status".loc,
                        value: shortcutTargetIsInstalled(definition)
                            ? "zc.shortcut.installed".loc
                            : "zc.shortcut.notInstalledStatus".loc)
                }

                Section {
                    Button("zc.shortcut.open".loc, systemImage: "arrow.up.forward.app") {
                        dismiss()
                        home.launch(model, from: model.homeKey.map(HomeItem.app))
                    }
                } footer: {
                    Text("zc.shortcut.footer %@".localizeWithFormat(definition.displayName))
                }
            }

            Section {
                Button("zc.home.removeApp".loc, systemImage: "minus.circle", role: .destructive) {
                    dismiss()
                    home.requestRemoval(of: model)
                }
            }
        }
    }

    private func row(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundColor(.gray)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}
