import SwiftUI

struct ListPage: View {
  @Environment(PanelModel.self) private var model

  var body: some View {
    let sections = model.snapshot.sections
    PageLayout(header: { EmptyView() }, content: {
      if sections.isEmpty {
        EmptyList()
      } else {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(sections) { section in
            SectionView(section: section)
          }
        }
        .padding(.bottom, 4)
      }
    }, footer: { ListFooter() })
  }
}

/// A section: its caption, its rows, then its fold. Accounts with no reading yet need none when they
/// come first; the hidden accounts are a fold of their own.
private struct SectionView: View {
  let section: Section
  @Environment(PanelModel.self) private var model

  var body: some View {
    switch section.kind {
    case .pending where model.snapshot.sections.first?.kind == .pending:
      Rows(rows: section.unfolded).padding(.top, 8)
    case .hidden:
      FoldView(section: section).padding(.top, 5)
    default:
      Text(model.wording.caption(section.kind))
        .font(Theme.caption)
        .foregroundStyle(Color.secondaryText)
        .padding(.leading, Theme.margin)
        .padding(.top, 10)
        .padding(.bottom, 3)
        .accessibilityAddTraits(.isHeader)
      Rows(rows: section.unfolded)
      if !section.folded.isEmpty { FoldView(section: section) }
    }
  }
}

private struct Rows: View {
  let rows: [Row]
  var inFold = false

  var body: some View {
    VStack(spacing: 1) {
      ForEach(rows) { AccountRow(row: $0, inFold: inFold) }
    }
  }
}

/// "4 more" under a section, or "2 hidden": a chevron that turns open, and the rows it lets out. Opened and lit, the
/// label and its rows light as one block.
private struct FoldView: View {
  let section: Section
  @Environment(PanelModel.self) private var model

  var body: some View {
    let item = PanelModel.Item.fold(section.kind)
    let open = model.openFolds.contains(section.kind)
    let light = model.light(of: item)
    let label = model.wording.fold(section.kind, count: section.folded.count)
    VStack(spacing: 0) {
      Button { model.press(item) } label: {
        HStack(spacing: 4) {
          Text(label).font(Theme.caption)
          Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .bold))
            .rotationEffect(.degrees(open ? 90 : 0))
        }
        .foregroundStyle(Color.secondaryText)
        .padding(.leading, Theme.margin)
        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
      }
      .buttonStyle(BareButtonStyle())
      .accessibilityLabel(label)
      .accessibilityValue(open ? "unfolded" : "folded")
      .item(item)
      if open {
        Rows(rows: section.folded, inFold: true)
          .padding(.bottom, 4)
          .transition(.opacity)
      }
    }
    .clipped()
    .highlight(light, fill: light != nil, radius: open ? Theme.foldRadius : Theme.litRadius, inset: Theme.litInset)
  }
}

private struct ListFooter: View {
  @Environment(PanelModel.self) private var model

  var body: some View {
    let status = model.wording.footer(model.snapshot, lookingForLogins: model.lookingForLogins,
                                      refreshing: model.refreshing)
    HStack(spacing: 2) {
      // Nothing to say before the first reading; an empty text would still be a VoiceOver stop.
      if !status.isEmpty {
        Text(status).font(Theme.line).foregroundStyle(Color.tertiaryText).lineLimit(1)
      }
      Spacer(minLength: 8)
      IconButton(symbol: "gearshape", label: Wording.settings, item: .settings)
      IconButton(symbol: "power", label: "Quit Turnscope", item: .quit)
    }
    .padding(.leading, Theme.margin)
    .padding(.trailing, 8)
    .padding(.top, 4)
    .padding(.bottom, 5)
  }
}

private struct EmptyList: View {
  @Environment(PanelModel.self) private var model

  var body: some View {
    let installed = model.snapshot.installedAgents
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 2) {
        Text(Wording.emptyTitle).font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.primaryText)
          .accessibilityAddTraits(.isHeader)
        Text(Wording.emptyBody).font(.system(size: 13)).foregroundStyle(Color.secondaryText)
      }
      .padding(.horizontal, Theme.margin)
      .padding(.top, 14)
      .padding(.bottom, 6)
      ForEach(installed, id: \.self) { agent in
        HStack(spacing: 0) {
          MarkView(name: Mark.name(agent)).frame(width: Theme.textColumn - Theme.margin, alignment: .leading)
          VStack(alignment: .leading, spacing: 0) {
            Text(agent.name).font(Theme.title).foregroundStyle(Color.primaryText)
            Text(hint(agent)).font(.system(size: 12)).foregroundStyle(Color.secondaryText)
          }
        }
        .padding(.horizontal, Theme.margin)
        .frame(height: Theme.rowHeight)
        .accessibilityElement(children: .combine)
      }
      if let others = model.wording.alsoWorksWith(installed) {
        Text(others)
          .font(.system(size: 12))
          .foregroundStyle(Color.hintText)
          .padding(.horizontal, Theme.margin)
          .padding(.top, 8)
      }
    }
    .padding(.bottom, 10)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func hint(_ agent: Agent) -> AttributedString {
    var text = (try? AttributedString(markdown: model.wording.signInHint(agent))) ?? AttributedString()
    for run in text.runs where run.inlinePresentationIntent?.contains(.code) == true {
      text[run.range].font = .system(size: 12).monospaced()
    }
    return text
  }
}

/// One account: a 42 pt header (mark, title and nickname, the headline or status, the number and countdown), and when
/// open its limits and facts, fading in inside the row's growing box so they never draw over the rows below.
struct AccountRow: View {
  let row: Row
  var inFold = false
  @Environment(PanelModel.self) private var model

  var body: some View {
    let open = model.openRow == row.id
    let light = model.light(of: .row(row.id))
    let wording = model.wording
    let now = model.snapshot.at
    VStack(alignment: .leading, spacing: 0) {
      header(wording, now, open: open)
        // The row's button is behind what it shows, so the nickname can be a button of its own.
        .background {
          Button { model.press(.row(row.id)) } label: { Color.clear }
            .buttonStyle(BareButtonStyle())
            .accessibilityLabel(wording.spoken(row, at: now))
            .accessibilityAddTraits(open ? .isSelected : [])
            .accessibilitySortPriority(1)
        }
        .overlay(alignment: .trailing) {
          if !open, let hideButton { hide(hideButton) }
        }
      if open {
        RowDetails(row: row)
          .contentShape(Rectangle())
          .onTapGesture { model.press(.row(row.id)) }
          // Inside the clip, so it grows into view with the box rather than landing below it.
          .overlay(alignment: .bottomTrailing) {
            if let hideButton { hide(hideButton).padding(.bottom, 7) }
          }
          .transition(.opacity)
      }
    }
    .clipped()
    .accessibilityElement(children: .contain)
    .item(.row(row.id))
    .highlight(light, fill: open || light != nil, radius: Theme.litRadius,
               inset: inFold ? Theme.litInsetInFold : Theme.litInset)
  }

  private var hideButton: String? {
    guard model.hasHideButton(row) else { return nil }
    return row.hidden ? "Show" : "Hide"
  }

  private func hide(_ title: String) -> some View {
    SmallButton(title: title, item: .hide(row.id), spoken: "\(title) \(row.title)").padding(.trailing, Theme.margin)
  }

  private var needsPerson: Bool { row.status?.needsAttention == true }

  private func header(_ wording: Wording, _ now: Date, open: Bool) -> some View {
    let countdown = needsPerson ? nil : wording.countdown(row, at: now)
    return HStack(spacing: 0) {
      MarkView(name: Mark.name(row.provider), tint: needsPerson ? nil : row.urgency.tint)
        .frame(width: Theme.textColumn - Theme.margin, alignment: .leading)
        .passive()
      VStack(alignment: .leading, spacing: 0) {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
          // A long title gives way to a nickname, which the person chose, but not to the words Add nickname.
          Text(row.title).font(Theme.title).foregroundStyle(Color.primaryText).passive()
            .layoutPriority(row.nickname == nil && model.editing != .nickname(row.id) ? 1 : 0)
          if open || row.nickname != nil {
            NicknameView(row: row, open: open).padding(.leading, 6).transition(.opacity)
          }
          Spacer(minLength: 8)
          if !needsPerson {
            Text(wording.number(row) ?? "–")
              .font(Theme.number)
              .foregroundStyle(row.urgency.tint ?? .primaryText)
              .contentTransition(.numericText())
              .layoutPriority(1)
              .passive()
          }
        }
        HStack(alignment: .firstTextBaseline, spacing: 0) {
          Text(wording.subtitle(row))
            .foregroundStyle(needsPerson && !row.hidden ? Color.amber : .secondaryText)
          Spacer(minLength: 8)
          if let countdown {
            Text(countdown.text).foregroundStyle(countdown.amber ? Color.amber : .secondaryText)
          }
        }
        .font(Theme.line)
        .passive()
      }
      .lineLimit(1)
      // A closed row's Hide sits where the number would be.
      .padding(.trailing, hideButton != nil && model.openRow != row.id ? 52 : 0)
    }
    .padding(.horizontal, Theme.margin)
    .frame(height: Theme.rowHeight)
  }
}

struct RowDetails: View {
  let row: Row
  @Environment(PanelModel.self) private var model

  var body: some View {
    let wording = model.wording
    let now = model.snapshot.at
    let facts = wording.facts(row, at: now)
    VStack(alignment: .leading, spacing: 10) {
      ForEach(row.limits, id: \.limit.id) { limit in
        LimitView(limit: limit, wording: wording, now: now)
      }
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 3) {
        ForEach(facts.indices, id: \.self) { index in
          GridRow {
            Text(facts[index].label).foregroundStyle(Color.hintText).lineLimit(1).accessibilityHidden(true)
            // Emails and keys (no spaces) are cut in the middle; sentences wrap.
            Text(facts[index].value)
              .foregroundStyle(Color.bodyText)
              .lineLimit(facts[index].value.contains(" ") ? 2 : 1)
              .truncationMode(.middle)
              .fixedSize(horizontal: false, vertical: true)
              // Room at the foot for Hide or Show.
              .padding(.trailing, index == facts.count - 1 ? 52 : 0)
              .accessibilityLabel("\(facts[index].label): \(facts[index].value)")
          }
        }
      }
      .font(Theme.label)
      .padding(.top, row.limits.isEmpty ? 0 : 6)
    }
    .padding(.leading, Theme.textColumn)
    .padding(.trailing, Theme.margin)
    .padding(.top, 8)
    .padding(.bottom, 10)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private extension View {
  /// What the row's button already says and does: not in the pointer's or VoiceOver's way.
  func passive() -> some View { allowsHitTesting(false).accessibilityHidden(true) }
}

/// The nickname after the name, and in an open row a pencil to change it, lit like the panel's other icons. Pressing
/// either writes in place, where the nickname stays.
private struct NicknameView: View {
  let row: Row
  let open: Bool
  @Environment(PanelModel.self) private var model

  var body: some View {
    let item = PanelModel.Item.nickname(row.id)
    let light = open ? model.light(of: item) : nil
    Group {
      // They're in the same place, so one takes over from the other rather than fading through it.
      if model.editing == item {
        NicknameField(row: row).transition(.identity)
      } else {
        Button { model.press(item) } label: {
          // Beside a long title the nickname goes without its pencil.
          ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
              name(light)
              pencil(light)
            }
            if row.nickname == nil { pencil(light) } else { name(light).lit(light, fill: .clear) }
          }
          .padding(.vertical, 3)  // easier to hit
        }
        .buttonStyle(BareButtonStyle())
        .help(row.nickname == nil ? Wording.addNickname : Wording.editNickname)
        .accessibilityLabel("Nickname for \(row.title)")
        .accessibilityValue(row.nickname ?? "")
        .allowsHitTesting(open)
        .accessibilityHidden(!open)
        .transition(.identity)
      }
    }
    .font(Theme.nickname)
    .item(item)
    .padding(.vertical, -3)
  }

  @ViewBuilder private func name(_ light: PanelModel.Light?) -> some View {
    if let nickname = row.nickname {
      Text(nickname).foregroundStyle(light == nil ? Color.secondaryText : .primaryText)
    }
  }

  private func pencil(_ light: PanelModel.Light?) -> some View {
    Image(systemName: "square.and.pencil")
      .foregroundStyle(light == nil ? Color.tertiaryText : .primaryText)
      .offset(y: -1)  // onto the text's baseline, which is also the middle of its square
      .lit(light, fill: .buttonFill)
      .padding(.horizontal, 2)
      .opacity(open ? 1 : 0)
  }
}

private extension View {
  /// The highlight, as far out on every side and taking no room of its own.
  func lit(_ light: PanelModel.Light?, fill: Color) -> some View {
    background { if light != nil { RoundedRectangle(cornerRadius: 5, style: .continuous).fill(fill).padding(-2) } }
      .overlay { if light == .keys { FocusRing(radius: 5).padding(-2) } }
  }
}

/// Apple's plain text field with nothing drawn around it, so writing a nickname looks like the nickname. As wide as the
/// name as it's typed, up to 40 characters. Each change is saved as typed (the engine trims what it keeps); Esc puts
/// back what it was. Mounted only while editing, so opening a row doesn't spin up AppKit's text system.
private struct NicknameField: View {
  let row: Row
  @Environment(PanelModel.self) private var model
  @SwiftUI.State private var text: String
  @FocusState private var focused: Bool

  init(row: Row) {
    self.row = row
    _text = SwiftUI.State(initialValue: row.nickname ?? "")
  }

  var body: some View {
    let item = PanelModel.Item.nickname(row.id)
    // As wide as the name as typed (or the prompt), plus room for the caret.
    Text(text.isEmpty ? Wording.nickname : text).lineLimit(1).padding(.trailing, 2).hidden()
      .overlay(alignment: .leading) {
        TextField(Wording.nickname, text: $text, prompt: Text(Wording.nickname).foregroundStyle(Color.tertiaryText))
          .textFieldStyle(.plain)
          .focused($focused)
          .accessibilityLabel("Nickname for \(row.title)")
          .onAppear { focused = true }
          .onChange(of: text) {
            if text.count > Clean.nickname { text = String(text.prefix(Clean.nickname)) }
            if model.editing == item { model.setNickname(text, for: row.id) }
          }
          .onChange(of: focused) {
            if !focused, model.editing == item { model.finishEditing() }
          }
      }
      .foregroundStyle(Color.primaryText)
  }
}

struct LimitView: View {
  let limit: LimitRow
  let wording: Wording
  let now: Date

  var body: some View {
    let reset = wording.reset(limit, at: now)
    let pace = wording.pace(limit, at: now)
    let tint: Color? = limit.urgency == .out && limit.limit.stops ? .red : limit.urgency == .ok ? nil : .amber
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .firstTextBaseline) {
        Text(limit.limit.name).font(Theme.limitName).foregroundStyle(Color.primaryText)
        Spacer(minLength: 8)
        Text(wording.left(limit.limit)).font(Theme.label).foregroundStyle(tint ?? .secondaryText)
      }
      LimitBar(share: limit.share, timeShare: limit.isFull ? nil : limit.timeShare, fill: tint ?? .barFill)
        .padding(.top, 4)
      if reset != nil || pace != nil {
        HStack(alignment: .firstTextBaseline) {
          Text(reset ?? "").foregroundStyle(Color.secondaryText)
          Spacer(minLength: 8)
          Text(pace ?? "").foregroundStyle(limit.urgency == .ok ? Color.secondaryText : .amber)
        }
        .font(Theme.line)
        .padding(.top, 2)
      } else {
        Color.clear.frame(height: 2)
      }
    }
    .lineLimit(1)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(wording.sentence(limit, at: now))
  }
}

struct LimitBar: View {
  let share: Double
  let timeShare: Double?
  let fill: Color

  var body: some View {
    Canvas { context, size in
      let barHeight: CGFloat = 4
      let barCorner: CGFloat = 0.75
      let tickWidth: CGFloat = 1.5
      let tickCorner: CGFloat = 0.5
      let midY = size.height / 2
      let barInset = (barHeight / 2) * Theme.slant
      let trackWidth = max(size.width - barHeight * Theme.slant, 0)
      let track = CGRect(x: barInset, y: midY - barHeight / 2, width: trackWidth, height: barHeight)
      let fillWidth = min(max(4, trackWidth * min(max(share, 0), 1)), trackWidth)
      let filled = CGRect(x: barInset, y: track.minY, width: fillWidth, height: barHeight)

      // Shear around midY so track, fill and pace marker stay strictly parallel at 12° on one horizontal scale.
      context.concatenate(CGAffineTransform(a: 1, b: 0, c: -Theme.slant, d: 1, tx: Theme.slant * midY, ty: 0))
      context.fill(Path(roundedRect: track, cornerRadius: barCorner), with: .color(.track))
      context.fill(Path(roundedRect: filled, cornerRadius: barCorner), with: .color(fill))

      if let timeShare {
        let tickMargin = midY * Theme.slant + tickWidth / 2
        let x = min(max(barInset + trackWidth * timeShare, tickMargin), size.width - tickMargin)
        var cutout = context
        cutout.blendMode = .destinationOut
        cutout.fill(Path(CGRect(x: x - tickWidth / 2 - 0.5, y: track.minY - 0.5, width: tickWidth + 1,
                                height: barHeight + 1)), with: .color(.black))
        let tick = CGRect(x: x - tickWidth / 2, y: 0, width: tickWidth, height: size.height)
        context.fill(Path(roundedRect: tick, cornerRadius: tickCorner), with: .color(.tick))
      }
    }
    .frame(height: 10)
  }
}
