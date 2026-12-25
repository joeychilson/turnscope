import SwiftUI

struct SettingsPage: View {
  @Environment(PanelModel.self) private var model

  var body: some View {
    let wording = model.wording
    PageLayout(header: { PageHeader(title: Wording.settings) }, content: {
      VStack(spacing: 3) {
        SettingsRow(symbol: "menubar.rectangle", label: Wording.menuBar) { EmptyView() }
          .accessibilityAddTraits(.isHeader)
        HStack(spacing: 8) {
          MenuBarCard(style: .allInUse)
          MenuBarCard(style: .mostUrgent)
        }
        .padding(.horizontal, Theme.margin)
        .padding(.bottom, 5)
        TopicRow(page: .notifications, symbol: "bell", label: Wording.notifications,
                 value: wording.notificationsSummary(model.settings, offInSystem: model.notificationsOffInSystem))
        TopicRow(page: .agents, symbol: "apple.terminal", label: Wording.agents,
                 value: wording.agentsSummary(installed: model.snapshot.installedAgents,
                                              statuses: model.limitsTools.statuses, failed: model.limitsTools.failed))
        SwitchRow(symbol: "power", label: Wording.openAtLogin, item: .openAtLogin, isOn: model.openAtLogin)
        if model.updates.canUpdate {
          SwitchRow(symbol: "arrow.down.circle", label: Wording.updateAutomatically, item: .updateAutomatically,
                    isOn: model.settings.updateAutomatically)
        }
      }
    }, footer: { SettingsFooter() })
  }
}

private struct SettingsFooter: View {
  @Environment(PanelModel.self) private var model

  var body: some View {
    let updates = model.updates
    HStack(spacing: 6) {
      Text(model.wording.updateLine(updates.phase))
        .foregroundStyle(updates.phase == .current ? Color.tertiaryText : Color.secondaryText)
        .lineLimit(1)
      Spacer(minLength: 8)
      if updates.phase == .current {
        TextButton(title: model.copied ? Wording.copied : Wording.copyDiagnostics, item: .copyDiagnostics)
      } else {
        SmallButton(title: model.wording.updateButton(updates.phase), item: .update)
          .fixedSize()
      }
    }
    .frame(minHeight: 20)
    .font(Theme.line)
    .padding(.leading, Theme.margin)
    .padding(.trailing, 10)
    .padding(.top, 8)
    .padding(.bottom, 10)
  }
}

struct PageHeader: View {
  let title: String

  var body: some View {
    HStack(spacing: 3) {
      IconButton(symbol: "chevron.left", label: "Back", item: .back, weight: .semibold)
      Text(title)
        .font(Theme.pageTitle)
        .foregroundStyle(Color.primaryText)
        .accessibilityAddTraits(.isHeader)
      Spacer(minLength: 0)
    }
    .padding(.leading, 9)
    .frame(height: 46)
  }
}

struct SettingsRow<Trailing: View>: View {
  let symbol: String
  var tint = Color.secondaryText
  let label: String
  /// False when the control on the right already says the label (a switch).
  var speaksLabel = true
  @ViewBuilder let trailing: Trailing

  var body: some View {
    HStack(spacing: 0) {
      HStack(spacing: 0) {
        Image(systemName: symbol)
          .font(.system(size: 13))
          .foregroundStyle(tint)
          .settingsLeading()
        Text(label).font(Theme.settingsRow).foregroundStyle(Color.primaryText)
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(label)
      .accessibilityHidden(!speaksLabel)
      Spacer(minLength: 8)
      trailing
    }
    .padding(.horizontal, Theme.margin)
    .frame(minHeight: 32)
  }
}

/// A section's caption on a Settings page; right under the page's header it needs no room above.
struct SettingsCaption: View {
  let text: String
  var top: CGFloat = 10

  var body: some View {
    Text(text)
      .font(Theme.caption)
      .foregroundStyle(Color.secondaryText)
      .padding(.horizontal, Theme.margin)
      .padding(.top, top)
      .accessibilityAddTraits(.isHeader)
  }
}

extension View {
  func settingsLeading() -> some View {
    frame(width: 20).frame(width: Theme.textColumn - Theme.margin, alignment: .leading)
  }
}

private struct TopicRow: View {
  let page: PanelModel.Page
  let symbol: String
  let label: String
  let value: (text: String, amber: Bool)?
  @Environment(PanelModel.self) private var model

  var body: some View {
    let item = PanelModel.Item.topic(page)
    let light = model.light(of: item)
    Button { model.press(item) } label: {
      SettingsRow(symbol: symbol, label: label) {
        HStack(spacing: 8) {
          Text(value?.text ?? "")
            .font(Theme.settingsRow)
            .foregroundStyle(value?.amber == true ? Color.amber : .secondaryText)
            .lineLimit(1)
          Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color.tertiaryText)
        }
      }
    }
    .buttonStyle(BareButtonStyle())
    .accessibilityLabel(label)
    .accessibilityValue(value?.text ?? "")
    .item(item)
    .highlight(light, fill: light != nil, radius: Theme.litRadius, inset: Theme.litInset)
  }
}

private struct SwitchRow: View {
  let symbol: String
  let label: String
  let item: PanelModel.Item
  let isOn: Bool

  var body: some View {
    SettingsRow(symbol: symbol, label: label, speaksLabel: false) {
      ItemSwitch(label: label, item: item, isOn: isOn)
    }
  }
}

/// A small switch that is one of its page's items: keys ring it, and flipping it goes through the model, which acts
/// on what it means at that moment. Drawn in SwiftUI rather than `NSSwitch`, whose macOS 26 hosting layer pulls in
/// RenderBox/Metal permanently on first use.
struct ItemSwitch: View {
  let label: String
  let item: PanelModel.Item
  let isOn: Bool
  @Environment(PanelModel.self) private var model

  var body: some View {
    Button { model.press(item) } label: {
      ZStack(alignment: isOn ? .trailing : .leading) {
        Capsule()
          .fill(isOn ? Color.accentColor : .outline)
          .overlay {
            if !isOn { Capsule().strokeBorder(Color.hairline, lineWidth: 0.5) }
          }
        Capsule()
          .fill(.white)
          .frame(width: 20, height: 14)
          .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
          .padding(2)
      }
      .frame(width: 36, height: 18)
      .contentShape(Capsule())
    }
    .buttonStyle(BareButtonStyle())
    .accessibilityLabel(label)
    .accessibilityValue(isOn ? "On" : "Off")
    .accessibilityAddTraits(.isToggle)
    .highlight(model.light(of: item), fill: false, radius: 9)
    .item(item)
  }
}

private struct TextButton: View {
  let title: String
  let item: PanelModel.Item
  @Environment(PanelModel.self) private var model

  var body: some View {
    Button { model.press(item) } label: {
      Text(title).foregroundStyle(Color.tertiaryText).padding(.horizontal, 6).frame(height: 20)
        .contentTransition(.opacity)
    }
    .buttonStyle(StepButtonStyle(light: model.light(of: item)))
    .item(item)
  }
}

struct MenuBarCard: View {
  let style: Settings.MenuBar
  @Environment(PanelModel.self) private var model

  var body: some View {
    let item = PanelModel.Item.card(style)
    let chosen = model.settings.menuBar == style
    let light = model.light(of: item)
    let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
    Button { model.press(item) } label: {
      VStack(spacing: 5) {
        Image(nsImage: Self.previews[style] ?? NSImage())
          .frame(maxWidth: .infinity)
          .frame(height: 28)
          .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.buttonFill))
        Text(model.wording.menuBarStyle(style))
          .font(Theme.settingsRow)
          .foregroundStyle(Color.primaryText)
      }
      .padding(.horizontal, 5)
      .padding(.top, 5)
      .frame(maxWidth: .infinity, minHeight: 62, alignment: .top)
      .background(shape.fill(light != nil ? Color.highlight : .clear))
      .overlay {
        shape.strokeBorder(chosen ? Color.accentColor : .outline, lineWidth: chosen ? 2 : 1)
      }
      .contentShape(shape)
    }
    .buttonStyle(BareButtonStyle())
    .accessibilityLabel(model.wording.menuBarStyle(style))
    .accessibilityValue(model.wording.menuBarStyleSummary(style))
    .accessibilityAddTraits(chosen ? .isSelected : [])
    .highlight(light, fill: false, radius: 10)
    .item(item)
  }

  /// Drawn once: the example never changes, and the image draws itself for the panel's appearance.
  private static let previews = Dictionary(uniqueKeysWithValues: [Settings.MenuBar.allInUse, .mostUrgent].map {
    ($0, MenuBarPicture.example($0).image(height: 22))
  })
}

/// Settings › Notifications: a switch for each notice. When macOS has Turnscope's notifications off, that comes first,
/// with Open, and the switches wait greyed.
struct NotificationsPage: View {
  @Environment(PanelModel.self) private var model

  var body: some View {
    let off = model.notificationsOffInSystem
    PageLayout(header: { PageHeader(title: Wording.notifications) }, content: {
      VStack(alignment: .leading, spacing: 3) {
        if off {
          SettingsRow(symbol: "bell.slash", tint: .amber, label: Wording.offInSystemSettings) {
            SmallButton(title: Wording.open, item: .openNotificationSettings,
                        spoken: "Open Turnscope's notification settings")
          }
          .padding(.bottom, 4)
        }
        VStack(alignment: .leading, spacing: 3) {
          SettingsCaption(text: Wording.notifyMeWhen, top: 0)
          ForEach(NoticeEvent.Kind.allCases, id: \.self) { kind in
            let label = model.wording.notify(kind)
            HStack(spacing: 8) {
              Text(label).font(Theme.settingsRow).foregroundStyle(Color.primaryText).accessibilityHidden(true)
              Spacer(minLength: 0)
              ItemSwitch(label: label, item: .notify(kind), isOn: model.settings[keyPath: Settings.notifies(kind)])
            }
            .padding(.horizontal, Theme.margin)
            .frame(minHeight: 32)
            .accessibilityElement(children: .contain)
          }
        }
        .disabled(off)
        .opacity(off ? 0.5 : 1)
      }
      .padding(.bottom, 12)
    }, footer: { EmptyView() })
  }
}
