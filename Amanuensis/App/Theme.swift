import SwiftUI
import UIKit

/// Canonical Ethan Schoonover Solarized Light palette with Solarized Blue accent.
enum Theme {
  // MARK: - UIKit Colors

  static let uiBase3 = UIColor(red: 253 / 255, green: 246 / 255, blue: 227 / 255, alpha: 1)  // #fdf6e3
  static let uiBase2 = UIColor(red: 238 / 255, green: 232 / 255, blue: 213 / 255, alpha: 1)  // #eee8d5
  static let uiBase1 = UIColor(red: 147 / 255, green: 161 / 255, blue: 161 / 255, alpha: 1)  // #93a1a1
  static let uiBase00 = UIColor(red: 101 / 255, green: 123 / 255, blue: 131 / 255, alpha: 1)  // #657b83
  static let uiBase01 = UIColor(red: 88 / 255, green: 110 / 255, blue: 117 / 255, alpha: 1)  // #586e75
  static let uiBase02 = UIColor(red: 7 / 255, green: 54 / 255, blue: 66 / 255, alpha: 1)  // #073642

  static let uiBlue = UIColor(red: 38 / 255, green: 139 / 255, blue: 210 / 255, alpha: 1)  // #268bd2
  static let uiGreen = UIColor(red: 133 / 255, green: 153 / 255, blue: 0 / 255, alpha: 1)  // #859900
  static let uiOrange = UIColor(red: 203 / 255, green: 75 / 255, blue: 22 / 255, alpha: 1)  // #cb4b16
  static let uiRed = UIColor(red: 220 / 255, green: 50 / 255, blue: 47 / 255, alpha: 1)  // #dc322f

  static let uiBackground = uiBase3
  static let uiSurface = uiBase2
  static let uiNavBarBackground = uiBase01
  static let uiNavBarTitle = uiBase3
  static var uiNavBarControlTint: UIColor {
    if #available(iOS 26.0, *) { uiBase02 } else { uiBase3 }
  }
  static let uiPrimaryText = uiBase01
  static let uiSecondaryText = uiBase00
  static let uiAccent = uiBlue

  // MARK: - SwiftUI Semantic Colors

  static let background = Color(uiColor: uiBase3)
  static let surface = Color(uiColor: uiBase2)
  static let navBarBackground = Color(uiColor: uiBase01)
  static let navBarTitle = Color(uiColor: uiBase3)
  static var navBarTint: Color { Color(uiColor: uiNavBarControlTint) }
  static let border = Color(uiColor: uiBase1).opacity(0.35)
  static let primaryText = Color(uiColor: uiBase01)
  static let secondaryText = Color(uiColor: uiBase00)
  static let tertiaryText = Color(uiColor: uiBase1)

  static let accent = Color(uiColor: uiBlue)
  static let green = Color(uiColor: uiGreen)
  static let orange = Color(uiColor: uiOrange)
  static let red = Color(uiColor: uiRed)

  @MainActor
  static func configureAppearance() {
    let navAppearance = UINavigationBarAppearance()
    navAppearance.configureWithOpaqueBackground()
    navAppearance.backgroundColor = uiNavBarBackground
    navAppearance.shadowColor = .clear
    navAppearance.titleTextAttributes = [.foregroundColor: uiNavBarTitle]
    navAppearance.largeTitleTextAttributes = [.foregroundColor: uiNavBarTitle]

    let navBar = UINavigationBar.appearance()
    navBar.standardAppearance = navAppearance
    navBar.scrollEdgeAppearance = navAppearance
    navBar.compactAppearance = navAppearance
    navBar.tintColor = uiNavBarControlTint

    let segmented = UISegmentedControl.appearance()
    segmented.backgroundColor = uiSurface
    segmented.selectedSegmentTintColor = uiBackground
    segmented.setTitleTextAttributes([.foregroundColor: uiSecondaryText], for: .normal)
    segmented.setTitleTextAttributes([.foregroundColor: uiPrimaryText], for: .selected)
  }
}

extension View {
  func solarizedNavigationBar() -> some View {
    let scheme: ColorScheme
    if #available(iOS 26.0, *) { scheme = .light } else { scheme = .dark }
    return
      self
      .navigationBarTitleDisplayMode(.inline)
      .toolbarBackground(Theme.navBarBackground, for: .navigationBar)
      .toolbarBackgroundVisibility(.visible, for: .navigationBar)
      .toolbarColorScheme(scheme, for: .navigationBar)
  }

  func solarizedNavigationBar(title: String) -> some View {
    self
      .navigationTitle(title)
      .solarizedNavigationBar()
      .toolbar {
        if #available(iOS 26.0, *) {
          ToolbarItem(placement: .principal) {
            Text(title)
              .font(.headline)
              .foregroundStyle(Theme.navBarTitle)
              .lineLimit(1)
              .accessibilityAddTraits(.isHeader)
          }
          .sharedBackgroundVisibility(.hidden)
        }
      }
  }

  func solarizedSheet() -> some View {
    self
      .tint(Theme.accent)
      .preferredColorScheme(.light)
      .presentationBackground(Theme.background)
  }
}
