import AppKit
import SwiftUI

/// The panel inside its window: pinned to the window's top and as tall as the top page, on the menu material with a
/// hairline edge and its own soft shadow. The rest of the window is transparent and lets clicks through.
struct PanelView: View {
  @Environment(PanelModel.self) private var model

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
    PageStack()
      .focusEffectDisabled()
      .frame(width: Theme.width)
      .clipShape(shape)
      .background(Backdrop())
      .overlay { shape.strokeBorder(Color.hairline, lineWidth: 0.5) }
      .background { Shadow(shape: shape) }
      .padding(.top, Theme.gap)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }
}

/// A soft shadow drawn only outside the panel's shape, so it never darkens the material.
private struct Shadow: View {
  let shape: RoundedRectangle

  var body: some View {
    shape.fill(.black)
      .shadow(color: .black.opacity(0.22), radius: 12, y: 5)
      .mask {
        ZStack {
          Rectangle().padding(-Theme.shadowRoom)
          shape.blendMode(.destinationOut)
        }
        .compositingGroup()
      }
      .allowsHitTesting(false)
  }
}

/// The look of macOS 26's own menu bar extra windows: the menu material blended behind the window, always active,
/// rounded by a stretchable mask (the one clip behind-window blending honours) so the corners hold as the panel grows.
private struct Backdrop: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.material = .menu
    view.blendingMode = .behindWindow
    view.state = .active
    view.maskImage = Self.mask
    return view
  }

  func updateNSView(_ view: NSVisualEffectView, context: Context) {}

  private static let mask: NSImage = {
    // A continuous corner reaches further along each edge than its radius.
    let corner = (Theme.radius * 1.6).rounded(.up)
    let image = NSImage(size: NSSize(width: corner * 2 + 1, height: corner * 2 + 1), flipped: false) { rect in
      NSColor.black.setFill()
      NSBezierPath(cgPath: Path(roundedRect: rect, cornerRadius: Theme.radius, style: .continuous).cgPath).fill()
      return true
    }
    image.capInsets = NSEdgeInsets(top: corner, left: corner, bottom: corner, right: corner)
    image.resizingMode = .stretch
    return image
  }()
}

/// The pages side by side: the top one in the panel, the ones under it off to the left, out of reach of the pointer
/// and VoiceOver. A push slides the new page in from the right while the one under it slides off to the left (a pop
/// the reverse), and the panel eases to the top page's height in the same motion.
struct PageStack: View {
  @Environment(PanelModel.self) private var model
  /// Once Settings has been visited, keep it parked off to the right instead of tearing down and rebuilding its view
  /// graph on every `⌘,`. Never created at launch, so idle memory before Settings stays untouched.
  @SwiftUI.State private var settingsWarm = false

  var body: some View {
    let top = model.pages.count - 1
    let shown = settingsWarm && model.pages == [.list] ? [.list, .settings] : model.pages
    StackLayout(top: top, maxHeight: model.maxHeight) {
      ForEach(Array(shown.enumerated()), id: \.element) { index, page in
        PageView(page: page)
          .geometryGroup()
          .allowsHitTesting(index == top)
          .accessibilityHidden(index != top)
          .transition(.move(edge: .trailing))
      }
    }
    .onChange(of: model.pages) {
      if !settingsWarm, model.pages.contains(.settings) { settingsWarm = true }
    }
  }
}

private struct PageView: View {
  let page: PanelModel.Page

  var body: some View {
    switch page {
    case .list: ListPage()
    case .settings: SettingsPage()
    case .notifications: NotificationsPage()
    case .agents: AgentsPage()
    case .accounts: AccountsPage()
    }
  }
}

private struct StackLayout: Layout {
  let top: Int
  let maxHeight: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard subviews.indices.contains(top) else { return CGSize(width: Theme.width, height: 0) }
    let height = subviews[top].sizeThatFits(ProposedViewSize(width: Theme.width, height: maxHeight)).height
    return CGSize(width: Theme.width, height: min(height, maxHeight))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for (index, subview) in subviews.enumerated() {
      let x = bounds.minX + CGFloat(index - top) * Theme.width
      subview.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                    proposal: ProposedViewSize(width: Theme.width, height: maxHeight))
    }
  }
}

/// A page: a header, the content, a footer. The content is as tall as it is; past the room under the menu bar it
/// scrolls, with an overlay scroller only. A page that fits has no scroll view at all, so no scroller can flash while
/// a row opens or the panel grows.
///
/// Crossing the room never cuts a motion short: the layout caps the content at the room in the same pass that grows
/// it, clipped above the pinned footer; the scroll view takes over (or gives way) only once the motion has settled,
/// when the swap shows exactly what was already on screen.
struct PageLayout<Header: View, Content: View, Footer: View>: View {
  private let header: Header
  private let content: Content
  private let footer: Footer
  @Environment(PanelModel.self) private var model
  @SwiftUI.State private var heights = MeasuredHeights()
  @SwiftUI.State private var overflows = false
  @SwiftUI.State private var scrolls = false
  @SwiftUI.State private var goesOn = GoesOn()

  init(@ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
    self.header = header()
    self.content = content()
    self.footer = footer()
  }

  var body: some View {
    PageFrame(maxHeight: model.maxHeight) {
      header.onGeometryChange(for: CGFloat.self, of: \.size.height) {
        heights.header = $0
        checkOverflow()
      }
      Group {
        if scrolls {
          ScrollViewReader { scroller in
            ScrollView {
              measured.background(OverlayScroller())
            }
            .onScrollGeometryChange(for: GoesOn.self) { geometry in
              let seen = geometry.visibleRect
              return GoesOn(up: seen.minY > 0.5, down: seen.maxY < geometry.contentSize.height - 0.5)
            } action: { _, now in
              withAnimation(.easeOut(duration: 0.15)) { goesOn = now }
            }
            // Rows fade out at an edge the page goes on past, instead of being cut at a line.
            .mask(EdgeFade(goesOn: goesOn))
            .onChange(of: model.lit) {
              // Only keys scroll the highlight into view.
              if model.light == .keys, let lit = model.lit { scroller.scrollTo(lit) }
            }
          }
          .id(model.generation)
        } else {
          measured
            .frame(maxHeight: .infinity, alignment: .top)
            .clipped()
        }
      }
      footer.onGeometryChange(for: CGFloat.self, of: \.size.height) {
        heights.footer = $0
        checkOverflow()
      }
    }
    .onChange(of: model.maxHeight) { checkOverflow() }
    .task(id: overflows) {
      guard overflows != scrolls else { return }
      try? await Task.sleep(for: .seconds(0.18 * Theme.slowMotion + 0.05))
      if !Task.isCancelled { scrolls = overflows }
    }
  }

  private func checkOverflow() {
    let next = heights.header + heights.content + heights.footer > model.maxHeight
    if next != overflows { overflows = next }
  }

  private var measured: some View {
    content
      .fixedSize(horizontal: false, vertical: true)
      .onGeometryChange(for: CGFloat.self, of: \.size.height) {
        heights.content = $0
        checkOverflow()
      }
  }
}

/// Keeps a page's measured heights outside SwiftUI `@State` so geometry reads only re-render the page when `overflows`
/// actually flips.
private final class MeasuredHeights {
  var header: CGFloat = 0
  var content: CGFloat = 0
  var footer: CGFloat = 0
}

private struct GoesOn: Equatable {
  var up = false
  var down = false
}

private struct EdgeFade: View {
  let goesOn: GoesOn

  var body: some View {
    VStack(spacing: 0) {
      LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
        .frame(height: goesOn.up ? Theme.edgeFade : 0)
      Color.black
      LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
        .frame(height: goesOn.down ? Theme.edgeFade : 0)
    }
  }
}

/// The header at the top, the footer pinned to the bottom, the content between them: as tall as it is, capped so
/// the page stays within `maxHeight`.
private struct PageFrame: Layout {
  let maxHeight: CGFloat

  struct Cache {
    var header: CGFloat = 0
    var footer: CGFloat = 0
  }

  func makeCache(subviews: Subviews) -> Cache { Cache() }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
    let width = proposal.width ?? Theme.width
    let unconstrained = ProposedViewSize(width: width, height: nil)
    guard subviews.count == 3 else {
      let total = subviews.reduce(0) { $0 + $1.sizeThatFits(unconstrained).height }
      return CGSize(width: width, height: min(total, maxHeight))
    }
    cache.header = subviews[0].sizeThatFits(unconstrained).height
    let content = subviews[1].sizeThatFits(unconstrained).height
    cache.footer = subviews[2].sizeThatFits(unconstrained).height
    return CGSize(width: width, height: min(cache.header + content + cache.footer, maxHeight))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
    guard subviews.count == 3 else { return }
    let width = bounds.width
    subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: width, height: cache.header))
    subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + cache.header),
                      proposal: ProposedViewSize(width: width, height: max(bounds.height - cache.header - cache.footer, 0)))
    subviews[2].place(at: CGPoint(x: bounds.minX, y: bounds.maxY - cache.footer),
                      proposal: ProposedViewSize(width: width, height: cache.footer))
  }
}

/// Keeps a page's scroller in the overlay style, even with a mouse attached.
private struct OverlayScroller: NSViewRepresentable {
  func makeNSView(context: Context) -> Finder { Finder() }
  func updateNSView(_ view: Finder, context: Context) {}

  final class Finder: NSView {
    private var observer: NSObjectProtocol?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      // A block observer stays registered until removed: drop it when the scroll view leaves (every close makes a
      // new one).
      guard window != nil else {
        observer.map(NotificationCenter.default.removeObserver)
        observer = nil
        return
      }
      overlay()
      guard observer == nil else { return }
      // The scroll view resets its style when the preference changes; set it again after it has.
      observer = NotificationCenter.default.addObserver(
        forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in self?.overlay() }
      }
    }

    private func overlay() { enclosingScrollView?.scrollerStyle = .overlay }
  }
}
