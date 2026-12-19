//
//  SettingsRootList.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The list Settings opens on, holding SettingsRootSections' rows. On iPhone
/// each row pushes its page. On iPad the list is the sidebar of Settings'
/// split view and picks the page that shows beside it, as in the iPad's
/// Settings app.
struct SettingsRootList: View {
    /// On iPad, the page picked in the sidebar. Nil on iPhone, where the list
    /// has nothing to pick and each row pushes its page.
    var selection: Binding<SettingsPage?>?

    @Environment(ZeusConnection.self) private var connection
    @Environment(HomeScreenModel.self) private var model
    /// What's typed into the search field, whose results take the list's
    /// place while there's any.
    @State private var query = ""
    /// Pushes the wallpaper page when Settings was opened on it
    /// from SideStore's menu (2.0.0.9).
    @State private var opensWallpaper = false
    /// Pushes Advanced when Settings was opened on it from an
    /// APK app's settings, on the way to its ZCDroid page
    /// (2.0.0.24).
    @State private var opensAdvanced = false

    var body: some View {
        Group {
            // Only the iPad passes a selection, and the device never changes,
            // so the list never switches between the two.
            if let selection {
                List(selection: selection) {
                    content
                }
            } else {
                List {
                    content
                }
            }
        }
        // At the bottom on iPhone, as in the Settings app, and always at the
        // top of the sidebar on iPad.
        .searchable(text: $query, placement: SharedModel.isPhone ? .automatic : .navigationBarDrawer(displayMode: .always))
        .settingsBottomSearch()
        // Zeus may have brought a certificate, or the launch check found a
        // problem, since Settings last looked.
        .onAppear(perform: connection.reload)
        .background {
            if selection == nil {
                NavigationLink(destination: SettingsPageView(page: .wallpaper), isActive: $opensWallpaper) {
                    EmptyView()
                }
                .hidden()
                NavigationLink(destination: SettingsPageView(page: .advanced), isActive: $opensAdvanced) {
                    EmptyView()
                }
                .hidden()
            }
        }
        .onAppear {
            if model.settingsInitialPage == .wallpaper {
                model.settingsInitialPage = nil
                if selection == nil {
                    opensWallpaper = true
                }
            }
            if model.settingsInitialPage == .advanced {
                model.settingsInitialPage = nil
                if selection == nil {
                    opensAdvanced = true
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if query.isEmpty {
            SettingsRootSections()
        } else {
            SettingsSearchResults(query: query)
        }
    }
}

extension View {
    /// Puts the search field of a page of Settings along the bottom on
    /// iPhone, as the Settings app has its search and Apps' on iOS 26 and
    /// later. iPad keeps search at the top.
    func settingsBottomSearch() -> some View {
        modifier(SettingsBottomSearch())
    }
}

/// Puts a page's search field along the bottom on iPhone.
private struct SettingsBottomSearch: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), SharedModel.isPhone {
            content.toolbar {
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
            }
        } else {
            content
        }
    }
}
