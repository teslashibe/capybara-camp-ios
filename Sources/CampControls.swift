import SwiftUI

struct CampSettingsField<Content: View>: View {
    let title: String
    var locked = false
    let content: Content
    init(_ title: String, locked: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title; self.locked = locked; self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 10)).foregroundStyle(campMuted)
            content.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).font(.system(size: 11)).controlSize(.small)
                .disabled(locked)
        }
    }
}

// Keep the entire visible field inside Menu's label. Padding on the Menu itself
// looks clickable but can leave space that does not open the native menu.
struct CampDropdownLabel: View {
    let title: String
    var icon: String? = nil
    @Environment(\.isEnabled) private var isEnabled
    var body: some View {
        HStack(spacing: 6) {
            if let icon { Image(systemName: icon).foregroundStyle(campMuted).accessibilityHidden(true) }
            Text(title).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(campMuted).accessibilityHidden(true)
        }.foregroundStyle(campInk).padding(.horizontal, 9)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 30)
            .background(.white.opacity(isEnabled ? 1 : 0.45))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(campInk.opacity(0.10)).allowsHitTesting(false))
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore).accessibilityLabel(title)
    }
}

extension View {
    /// Focusable without the blue system ring. A quiet outline in Camp's green
    /// marks keyboard focus only while Full Keyboard Access is on, so the focus
    /// a window gives its first control on launch stays invisible to pointer users.
    func campFocusable(_ enabled: Bool = true, cornerRadius: CGFloat = 7) -> some View {
        overlay { CampFocusOutline(cornerRadius: cornerRadius) }.focusable(enabled).focusEffectDisabled()
    }
}

private struct CampFocusOutline: View {
    @Environment(\.isFocused) private var focused
    let cornerRadius: CGFloat
    var body: some View {
        if focused && NSApp.isFullKeyboardAccessEnabled {
            RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(campGreen.opacity(0.6), lineWidth: 1.5).allowsHitTesting(false)
        }
    }
}

/// An error or warning line: Camp's warning colour plus an icon, so colour is
/// never the only sign that something needs attention. Without a size it
/// takes the surrounding font.
struct CampErrorText: View {
    let message: String
    var size: CGFloat?
    init(_ message: String, size: CGFloat? = nil) { self.message = message; self.size = size }
    var body: some View {
        let line = HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
            Text(message).fixedSize(horizontal: false, vertical: true)
        }.foregroundStyle(campWarning).accessibilityElement(children: .combine)
        if let size { line.font(.system(size: size)) } else { line }
    }
}

/// A provider, helper, Camp or planning state as a plain sentence-case label,
/// so raw values such as "unknown" or "needs_review" never reach the screen
/// and one state reads the same on every screen.
func campStateLabel(_ value: String) -> String {
    switch value {
    case "", "unknown": return "Status unavailable"
    case "outcome_unknown": return "Unconfirmed"
    case "pending": return "Waiting"
    case "starting", "claimed": return "Starting"
    case "running", "started": return "Running"
    case "waiting", "pending_approval": return "Waiting for approval"
    case "needs_review", "needsReview": return "Needs review"
    case "cancel_requested": return "Stopping"
    default:
        let words = value.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ").lowercased()
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}

struct CampIconLabel: View {
    let symbol: String
    var body: some View {
        Image(systemName: symbol).frame(width: 28, height: 28).contentShape(Rectangle())
    }
}

struct CampKeyboardAction: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    let action: () -> Void
    func body(content: Content) -> some View {
        content.campFocusable()
            .onKeyPress(keys: [.space, .return]) { _ in
                guard isEnabled else { return .ignored }
                action()
                return .handled
            }
    }
}

struct CampPlainButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    var body: some View {
        Button(action: action, label: label).buttonStyle(.plain)
            .modifier(CampKeyboardAction(action: action))
    }
}
import AppKit

// All task types use the reference's six fixed slots. Long titles and a second
// planning model must not move the status or actions into a neighboring card.
// The card's surface is one Open button behind its content: the title, body and
// empty space let clicks through to it (plain labels in the slots do the same
// with allowsHitTesting(false)), while the menus and buttons in front keep
// their own. VoiceOver reads it first, named by the title and status, and the
// inner controls follow inside the card.
struct CampTaskCard<Heading: View, Models: View, Status: View, Actions: View>: View {
    @ObservedObject var store: CampStore
    let session: CampSession
    let spokenStatus: String
    let open: () -> Void
    let heading: Heading
    let models: Models
    let status: Status
    let actions: Actions
    @State private var hovered = false
    init(store: CampStore, session: CampSession, spokenStatus: String, open: (() -> Void)? = nil,
         @ViewBuilder heading: () -> Heading, @ViewBuilder models: () -> Models,
         @ViewBuilder status: () -> Status, @ViewBuilder actions: () -> Actions) {
        self.store = store; self.session = session; self.spokenStatus = spokenStatus
        self.open = open ?? { store.open(session) }
        self.heading = heading(); self.models = models(); self.status = status(); self.actions = actions()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            heading.frame(height: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(session.title).font(.system(size: 13, weight: .medium)).lineLimit(2)
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .topLeading).frame(height: 32, alignment: .top)
                Label(store.projectSummary(session), systemImage: "folder").font(.system(size: 10)).foregroundStyle(campMuted)
                    .lineLimit(1).frame(height: 13)
                // A provider profile's name is already on the card's provider row.
                HStack { Text(session.backend != nil && session.sourceLabel == session.displayProvider ? "" : session.sourceLabel).lineLimit(1); Spacer(minLength: 4)
                    Text(Date(timeIntervalSince1970: session.updated), style: .relative).lineLimit(1)
                }.font(.system(size: 10)).foregroundStyle(campMuted).frame(height: 13)
            }.frame(maxWidth: .infinity, alignment: .leading).frame(height: 67)
                .allowsHitTesting(false).accessibilityHidden(true)
            Rectangle().fill(Color(hex: 0xECECE7)).frame(height: 1).allowsHitTesting(false)
            models.frame(maxWidth: .infinity, alignment: .leading).frame(height: 52)
            status.font(.system(size: 10)).foregroundStyle(campMuted).frame(maxWidth: .infinity, alignment: .leading).frame(height: 28)
                .allowsHitTesting(false).accessibilityHidden(true)
            actions.font(.system(size: 10)).foregroundStyle(campMuted).frame(maxWidth: .infinity).frame(height: 28)
                .overlay(alignment: .top) { Rectangle().fill(Color(hex: 0xF0F0EC)).frame(height: 1).allowsHitTesting(false) }
        }.padding(14).frame(maxWidth: .infinity).frame(height: 264, alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .background { surface }
            .onHover { inside in
                guard inside != hovered else { return }
                hovered = inside
                if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
            // Opening the card replaces the board before the pointer leaves it.
            .onDisappear { if hovered { hovered = false; NSCursor.pop() } }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(session.title)
    }
    private var surface: some View {
        Button(action: open) {
            // A light lift under the pointer.
            RoundedRectangle(cornerRadius: 10).fill(.white)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(hex: hovered ? 0xC4C6BC : 0xDEDFD8)))
                .shadow(color: campInk.opacity(hovered ? 0.14 : 0), radius: 2.5, y: 1.5)
                .animation(.easeOut(duration: 0.12), value: hovered)
        }.buttonStyle(.plain)
            .modifier(CampCardDrag(store: store, session: session))
            .campFocusable(cornerRadius: 10)
            .onKeyPress(keys: [.space, .return]) { _ in open(); return .handled }
            .accessibilityLabel("\(session.title), \(spokenStatus.replacingOccurrences(of: " · ", with: ", "))")
            .accessibilityValue(store.projectSummary(session))
            .accessibilitySortPriority(1)
    }
}

// A card whose column people choose can be dragged by its surface to another
// column, which checks the same rules as the card's menus.
private struct CampCardDrag: ViewModifier {
    let store: CampStore
    let session: CampSession
    func body(content: Content) -> some View {
        if store.canChooseStage(session) {
            content.onDrag {
                store.beginCardDrag(session)
                return NSItemProvider(object: (CampStore.cardDragPrefix + session.id) as NSString)
            } preview: {
                VStack(alignment: .leading, spacing: 6) {
                    CampCardProvider(provider: session.provider, label: session.displayProvider)
                    Text(session.title).font(.system(size: 13, weight: .medium)).foregroundStyle(campInk).lineLimit(2)
                }.padding(12).frame(width: 220, alignment: .leading)
                    .background(.white, in: RoundedRectangle(cornerRadius: 10))
            }
        } else { content }
    }
}

struct CampCardProvider: View {
    let provider: String
    var label: String? = nil
    var body: some View {
        HStack(spacing: 5) {
            ProviderMark(provider: provider, size: 13, muted: true)
            Text(label ?? provider).font(.system(size: 10, weight: .medium)).foregroundStyle(campMuted).lineLimit(1)
        }
    }
}

// A pointer shortcut on a card. The card itself is the keyboard and
// VoiceOver Open button, so this one takes no focus.
struct CampCardOpenAction: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) { Text(title); Image(systemName: "chevron.right").font(.system(size: 8)) }
                .frame(minHeight: 28).contentShape(Rectangle())
        }.buttonStyle(.plain).focusable(false)
    }
}

struct PlanningCardModelRow<Content: View>: View {
    let provider: String
    let open: () -> Void
    @ViewBuilder let content: () -> Content
    var body: some View {
        HStack(spacing: 8) {
            Button(action: open) { CampCardProvider(provider: provider).frame(width: 62, alignment: .leading).frame(height: 26).contentShape(Rectangle()) }
                .buttonStyle(.plain).accessibilityLabel("Open \(provider) planner")
            content().frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: 26)
    }
}

struct PlanNavigationRequest: Equatable {
    var id: String
    var section: String
    var slot: Int?
    var nonce = UUID()
}

extension CampStore {
    func openPlan(_ session: CampSession, section: String = "Plans", slot: Int? = nil) {
        open(session)
        reviewingPlan = session.id
        planNavigation = PlanNavigationRequest(id: session.id, section: section, slot: slot)
    }
}

// App-owned sheets must allow the normal application delegate to save and quit.
// AppKit otherwise rejects termination before asking the delegate.
private struct CampWindowConfiguration: NSViewRepresentable {
    final class View: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configureWindow()
        }
        func configureWindow() {
            window?.preventsApplicationTerminationWhenModal = false
            window?.autorecalculatesKeyViewLoop = true
        }
    }
    func makeNSView(context: Context) -> View { View() }
    func updateNSView(_ view: View, context: Context) { view.configureWindow() }
}

extension View {
    func campWindowBehavior() -> some View {
        background(CampWindowConfiguration().frame(width: 0, height: 0).allowsHitTesting(false))
    }
}

struct CampSegmentedControl<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var icons: [Value: String] = [:]
    @FocusState private var focused: Value?
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button { selection = option.value } label: {
                    HStack(spacing: 4) {
                        if let icon = icons[option.value] { Image(systemName: icon).font(.system(size: 11)).accessibilityHidden(true) }
                        Text(option.title)
                    }.font(.system(size: 12)).lineLimit(1).padding(.horizontal, 6)
                        .frame(maxWidth: .infinity).frame(minHeight: 26)
                        .background(selection == option.value ? Color(hex: 0xCDCCC6) : .clear)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).campFocusable().focused($focused, equals: option.value)
                    .accessibilityLabel(option.title)
                    .accessibilityValue(selection == option.value ? "Selected" : "")
                    .onKeyPress(keys: [.space, .return]) { _ in
                        guard isEnabled else { return .ignored }
                        selection = option.value; return .handled
                    }
            }
        }.padding(1).background(Color(hex: 0xE4E3DE)).clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .contain)
            .onMoveCommand { direction in
                guard isEnabled, let focused, let index = options.firstIndex(where: { $0.value == focused }) else { return }
                let next: Int
                switch direction { case .left: next = max(0, index - 1); case .right: next = min(options.count - 1, index + 1); default: return }
                selection = options[next].value; self.focused = options[next].value
            }
    }
}

struct PlanningParticipant: Identifiable {
    let id: Int
    let provider: String
    let status: String

    static func progress(_ steps: [(phase: String, state: String)], planState: String) -> String {
        let states = Set(steps.map(\.state))
        if !states.isDisjoint(with: ["unknown", "outcome_unknown"]) { return campStateLabel("outcome_unknown") }
        if states.contains("failed") { return "Failed" }
        if states.contains("cancel_requested") { return "Stopping" }
        if !states.isDisjoint(with: ["starting", "running", "started", "claimed"]) { return "Working" }
        if states.contains("pending_approval") { return "Needs approval" }
        if states.contains("cancelled") { return "Cancelled" }
        if steps.contains(where: { $0.phase == "review" && $0.state == "completed" }) { return "Reviewed" }
        if steps.contains(where: { $0.phase == "draft" && $0.state == "completed" }) { return "Draft ready" }
        if planState == "paused" { return "Paused" }
        if planState == "cancelled" { return "Cancelled" }
        if planState == "running" || states.contains("queued") { return "Waiting" }
        if ["needs_review", "failed"].contains(planState) { return "Not started" }
        return "Ready"
    }
}

struct PlanningNavigation: View {
    @ObservedObject var store: CampStore
    let title: String
    let mode: PlanningMode
    let participants: [PlanningParticipant]
    @Binding var section: String
    @Binding var focusedSlot: Int?
    var sections = ["Plans", "Combined plan", "Implementation", "History"]
    var canImplement = true

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            VStack(alignment: .leading, spacing: 8) {
                ProviderBadge(provider: "Planning")
                Text(title).font(.system(size: 12, weight: .medium)).lineLimit(2)
            }.padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 7)
            CampPlainButton {
                section = "Plans"; focusedSlot = nil
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "bubble.left.and.bubble.right").frame(width: 16)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(mode == .single ? "Plan" : "Both chats").font(.system(size: 12, weight: .medium))
                        Text(mode == .single ? "One model" : "Independent plans and reviews").font(.system(size: 10)).foregroundStyle(campMuted)
                    }
                    Spacer(minLength: 0)
                }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background((section == "Plans" || section == "Reviews") && focusedSlot == nil ? campGreen.opacity(0.10) : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
            }.padding(.horizontal, 10)
            if mode == .comparison {
                VStack(spacing: 5) {
                    ForEach(participants) { participant in
                        CampPlainButton { section = "Plans"; focusedSlot = participant.id } label: {
                            HStack(spacing: 8) {
                                ProviderMark(provider: participant.provider, size: 15)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(participant.provider).font(.system(size: 11, weight: .medium))
                                    Text(participant.status).font(.system(size: 10)).foregroundStyle(campMuted)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.system(size: 8))
                            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                .background(ProviderMark.wash(participant.provider).opacity(focusedSlot == participant.id && section == "Plans" ? 1 : 0.55))
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                                .contentShape(Rectangle())
                        }.accessibilityLabel("Open \(participant.provider) planner").accessibilityValue(participant.status)
                    }
                }.padding(.leading, 24).padding(.trailing, 10)
            }
            ForEach(sections.filter { $0 != "Plans" && (mode == .comparison || $0 != "Combined plan") }, id: \.self) { value in
                CampPlainButton { section = value; focusedSlot = nil } label: {
                    Label(value == "History" ? "Planning history" : value,
                          systemImage: value == "History" ? "clock.arrow.circlepath" : value == "Implementation" ? "play" : "lightbulb")
                        .font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading).padding(8)
                        .background(section == value ? campGreen.opacity(0.10) : .clear).clipShape(RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                }.padding(.horizontal, 10).disabled(value == "Implementation" && !canImplement)
            }
            Divider().padding(.horizontal, 14).padding(.top, 8)
            RecentSessionsList(store: store)
        }.frame(width: 230)
    }
}

struct PlanningStageBar: View {
    let mode: PlanningMode
    @Binding var section: String
    var completed: Set<String> = []
    var canImplement = true
    var showImplementation = true
    var body: some View {
        let values = (mode == .single ? ["Plans"] : ["Plans", "Reviews", "Combined plan"]) + (showImplementation ? ["Implementation"] : [])
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(Array(values.enumerated()), id: \.element) { index, value in
                    CampPlainButton { section = value } label: {
                        HStack(spacing: 7) {
                            if completed.contains(value) { Image(systemName: "checkmark").font(.system(size: 9)) }
                            else { Text("\(index + 1)").font(.system(size: 10)).foregroundStyle(campMuted) }
                            Text(mode == .single && value == "Plans" ? "Plan" : value).font(.system(size: 11))
                        }.padding(.horizontal, 10).frame(height: 30)
                            .background(section == value ? Color(hex: 0xE4E3DE) : .clear).clipShape(RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                    }
                        .accessibilityElement(children: .ignore)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel(mode == .single && value == "Plans" ? "Plan" : value)
                        .accessibilityValue(value == "Implementation" && !canImplement ? "Unavailable until the plan is ready" : section == value ? "Selected" : completed.contains(value) ? "Complete" : "Not complete")
                        .disabled(value == "Implementation" && !canImplement)
                }
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
}

private struct CampTranscriptFrame: PreferenceKey {
    static let defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

// A fixed content width makes narrow planning columns wrap their transcripts
// instead of allowing text to draw over the adjacent provider's conversation.
// With `pinned`, the viewport reports whether the reader is at the end: new
// content at the bottom keeps it pinned, scrolling up releases it, and size
// changes only follow the bottom while it is pinned.
struct CampTranscriptViewport<Content: View>: View {
    let padding: CGFloat
    let pinned: Binding<Bool>?
    let followBottom: () -> Void
    let content: Content
    @State private var lastTop: CGFloat?
    init(padding: CGFloat = 14, pinned: Binding<Bool>? = nil, followBottom: @escaping () -> Void = {}, @ViewBuilder content: () -> Content) {
        self.padding = padding; self.pinned = pinned; self.followBottom = followBottom; self.content = content()
    }
    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                content.frame(width: max(0, viewport.size.width - padding * 2), alignment: .leading).padding(padding)
                    .background {
                        if pinned != nil { GeometryReader { frame in Color.clear.preference(key: CampTranscriptFrame.self, value: frame.frame(in: .named("campTranscript"))) } }
                    }
            }.clipped()
                .onPreferenceChange(CampTranscriptFrame.self) { frame in
                    guard let pinned else { return }
                    let atEnd = frame.maxY <= viewport.size.height + 40
                    let scrolledUp = lastTop.map { frame.minY > $0 + 0.5 } ?? false
                    lastTop = frame.minY
                    let next = atEnd || (pinned.wrappedValue && !scrolledUp)
                    if next != pinned.wrappedValue { pinned.wrappedValue = next }
                }
                // Re-pinned, for example by Jump to latest or a new session: measure afresh.
                .onChange(of: pinned?.wrappedValue ?? true) { _, value in if value { lastTop = nil } }
                .task(id: [viewport.size.width, viewport.size.height]) {
                    await Task.yield()
                    guard !Task.isCancelled, pinned?.wrappedValue ?? true else { return }
                    followBottom()
                }
        }.coordinateSpace(name: "campTranscript")
    }
}

// Shown over a transcript while the reader has scrolled away from the end.
struct CampJumpToLatest: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) { Label("Jump to latest", systemImage: "arrow.down").font(.system(size: 11)) }
            .controlSize(.small).padding(12).help("Scroll to the newest message and keep following")
    }
}

struct PlanningPaneRow<Content: View>: View {
    let slots: [Int]
    var spacing: CGFloat = 12
    @ViewBuilder let content: (Int) -> Content
    var body: some View {
        GeometryReader { bounds in
            let width = max(0, (bounds.size.width - spacing * CGFloat(max(0, slots.count - 1))) / CGFloat(max(1, slots.count)))
            HStack(alignment: .top, spacing: spacing) {
                ForEach(slots, id: \.self) { slot in
                    content(slot).frame(width: width, height: bounds.size.height)
                }
            }
        }
    }
}
