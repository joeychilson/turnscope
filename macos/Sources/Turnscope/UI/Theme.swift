import AppKit
import SwiftUI

/// The panel's measures, type and colours. Greys are opacities of black (light) and white (dark)
/// on the menu material, so they land where the system's hierarchical styles do in a menu bar extra.
nonisolated enum Theme {
  static let width: CGFloat = 340
  static let radius: CGFloat = 15
  static let margin: CGFloat = 16
  /// Where a row's text starts.
  static let textColumn: CGFloat = 44
  static let rowHeight: CGFloat = 42
  /// The highlight's inset from the panel's edges, and inside an opened fold.
  static let litInset: CGFloat = 6
  static let litInsetInFold: CGFloat = 10
  static let litRadius: CGFloat = 9
  static let foldRadius: CGFloat = 13
  /// Room around the panel inside its window for the shadow.
  static let shadowRoom: CGFloat = 24
  /// Under the menu bar.
  static let gap: CGFloat = 5
  /// Kept free under the panel's longest reach.
  static let bottomRoom: CGFloat = 12
  /// How far a scrolling page fades out at an edge it goes on past.
  static let edgeFade: CGFloat = 18
  /// Turnscope's 12° forward slant (`tan(12°)`), shared with the mark and site.
  static let slant: CGFloat = tan(12 * .pi / 180)

  // Type
  static let title = Font.system(size: 13, weight: .semibold)
  static let nickname = Font.system(size: 12)
  static let number = Font.system(size: 15, weight: .semibold).monospacedDigit()
  static let line = Font.system(size: 11).monospacedDigit()
  static let caption = Font.system(size: 11, weight: .semibold)
  static let limitName = Font.system(size: 12, weight: .medium)
  static let label = Font.system(size: 12)
  static let settingsRow = Font.system(size: 13)
  static let pageTitle = Font.system(size: 13, weight: .semibold)
  static let smallButton = Font.system(size: 11, weight: .medium)

  @MainActor static var motion: Animation? {
    NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeOut(duration: 0.18 * slowMotion)
  }

  #if DEBUG
  /// `TURNSCOPE_SLOW=10` stretches every motion, to film it.
  static let slowMotion = ProcessInfo.processInfo.environment["TURNSCOPE_SLOW"].flatMap(Double.init) ?? 1
  #else
  static let slowMotion = 1.0
  #endif
}

extension Color {
  static let primaryText = grey(0.66, 0.91)
  static let secondaryText = grey(0.61, 0.72)
  static let tertiaryText = grey(0.31, 0.37)
  /// Facts' values.
  static let bodyText = grey(0.65, 0.78)
  /// Facts' labels.
  static let hintText = grey(0.46, 0.57)
  static let barFill = grey(0.50, 0.50)
  static let tick = grey(0.70, 0.70)
  static let track = grey(0.105, 0.105)
  static let highlight = grey(0.052, 0.056)
  static let buttonFill = grey(0.075, 0.11)
  static let buttonHover = grey(0.12, 0.18)
  static let buttonPressed = grey(0.17, 0.25)
  static let outline = grey(0.14, 0.20)
  static let hairline = grey(0.09, 0.14)
  static let amber = Color(nsColor: .amber)
  static let red = Color(nsColor: .red)
  static let focusRing = Color(nsColor: .keyboardFocusIndicatorColor)

  static func grey(_ light: Double, _ dark: Double) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
      appearance.isDark ? NSColor(white: 1, alpha: dark) : NSColor(white: 0, alpha: light)
    })
  }
}

extension NSColor {
  /// Running low; chosen for contrast on the material.
  static let amber = dynamic(light: 0xBC5900, dark: 0xFF9230)
  static let red = dynamic(light: 0xCC1E19, dark: 0xFF4244)

  private static func dynamic(light: Int, dark: Int) -> NSColor {
    func color(_ hex: Int) -> NSColor {
      NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
              blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
    return NSColor(name: nil) { $0.isDark ? color(dark) : color(light) }
  }
}

extension NSAppearance {
  var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}

extension Urgency {
  var tint: Color? {
    switch self {
    case .out: .red
    case .low: .amber
    case .ok: nil
    }
  }
}

/// The provider and agent marks: template vectors compiled into the app's asset catalog, tinted where they're drawn.
enum Mark {
  static let turnscope = "turnscope"

  static func name(_ provider: Provider) -> String {
    switch provider {
    case .claude: "claude"
    case .chatgpt: "chatgpt"
    case .google: "google-ai"
    case .opencodeGo: "opencode"
    case .openrouter: "openrouter"
    }
  }

  static func name(_ agent: Agent) -> String {
    switch agent {
    case .claudeCode: "claude"
    case .codex: "chatgpt"
    case .opencode: "opencode"
    case .pi: "pi"
    case .antigravity: "google-ai"
    }
  }
}

struct MarkView: View {
  let name: String
  var tint: Color? = nil

  var body: some View {
    Image(name)
      .renderingMode(.template)
      .resizable()
      .frame(width: 16, height: 16)
      .foregroundStyle(tint ?? .secondaryText)
      .accessibilityHidden(true)
  }
}

extension View {
  /// Makes this view one of its page's items: the pointer lights it, and keys find it to scroll it into view. Where
  /// it sits in key order comes from `PanelModel.items(on:)`, never from the view.
  func item(_ item: PanelModel.Item) -> some View { modifier(ItemArea(item: item)) }

  func highlight(_ light: PanelModel.Light?, fill: Bool, radius: CGFloat, inset: CGFloat = 0) -> some View {
    background {
      if fill {
        RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Color.highlight).padding(.horizontal, inset)
      }
    }
    .overlay {
      if light == .keys { FocusRing(radius: radius).padding(.horizontal, inset) }
    }
  }
}

private struct ItemArea: ViewModifier {
  let item: PanelModel.Item
  @Environment(PanelModel.self) private var model

  func body(content: Content) -> some View {
    content
      .onHover { model.hover(item, $0) }
      // Found by its id with room around it, the keys scroll an item clear of a page's faded edge.
      .background { Color.clear.id(item).padding(.vertical, -Theme.edgeFade) }
  }
}

struct FocusRing: View {
  let radius: CGFloat

  var body: some View {
    RoundedRectangle(cornerRadius: radius + 2, style: .continuous)
      .stroke(Color.focusRing, lineWidth: 3)
      .padding(-2)
      .allowsHitTesting(false)
  }
}

/// A button that draws nothing of its own: rows, folds and topic rows draw their highlight themselves.
struct BareButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.contentShape(Rectangle())
  }
}

struct SmallButton: View {
  let title: String
  let item: PanelModel.Item
  /// What VoiceOver says, when the title alone doesn't say what it acts on ("Hide Claude Max").
  var spoken: String?
  @Environment(PanelModel.self) private var model

  var body: some View {
    Button { model.press(item) } label: {
      Text(title).font(Theme.smallButton).foregroundStyle(Color.primaryText).padding(.horizontal, 10).frame(height: 20)
    }
    .buttonStyle(StepButtonStyle(light: model.light(of: item), rest: .buttonFill, lit: .buttonHover,
                                 pressed: .buttonPressed))
    .accessibilityLabel(spoken ?? title)
    .item(item)
  }
}

/// Settings, Quit and Back: a 13 pt symbol in a 24 pt square. Lit shows the button fill and pressed goes one step
/// further, as a Mac toolbar button does.
struct IconButton: View {
  let symbol: String
  let label: String
  let item: PanelModel.Item
  var weight = Font.Weight.regular
  @Environment(PanelModel.self) private var model

  var body: some View {
    Button { model.press(item) } label: {
      Image(systemName: symbol).font(.system(size: 13, weight: weight)).foregroundStyle(Color.secondaryText)
        .frame(width: 24, height: 24)
    }
    .buttonStyle(StepButtonStyle(light: model.light(of: item)))
    .help(label)
    .accessibilityLabel(label)
    .item(item)
  }
}

struct StepButtonStyle: ButtonStyle {
  let light: PanelModel.Light?
  var rest = Color.clear
  var lit = Color.buttonFill
  var pressed = Color.buttonHover

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .background {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
          .fill(configuration.isPressed ? pressed : light != nil ? lit : rest)
      }
      .overlay { if light == .keys { FocusRing(radius: 6) } }
      .contentShape(Rectangle())
  }
}
