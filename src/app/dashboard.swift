// dashboard.swift - the main window: sidebar, pages, result banner, menu bar menus.
import AppKit
import SwiftUI

enum Page: String, CaseIterable, Identifiable {
    case overview, processor, graphics, cooling, battery, memory, network, processes, performance, camera, system, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: return "Overview"
        case .processor: return "Processor"
        case .graphics: return "Graphics"
        case .cooling: return "Cooling"
        case .battery: return "Battery"
        case .memory: return "Memory and disk"
        case .network: return "Network"
        case .processes: return "Processes"
        case .performance: return "Performance"
        case .camera: return "Camera"
        case .system: return "System"
        case .settings: return "Settings"
        }
    }
    var symbol: String {
        switch self {
        case .overview: return "laptopcomputer"
        case .processor: return "cpu"
        case .graphics: return "display"
        case .cooling: return "fan"
        case .battery: return "battery.75percent"
        case .memory: return "internaldrive"
        case .network: return "network"
        case .processes: return "list.bullet"
        case .performance: return "slider.horizontal.3"
        case .camera: return "camera"
        case .system: return "info.circle"
        case .settings: return "gearshape"
        }
    }
    static let groups: [(String, [Page])] = [
        ("Monitor", [.overview, .processor, .graphics, .cooling, .battery, .memory, .network, .processes]),
        ("Control", [.performance, .camera]),
        ("This Mac", [.system, .settings]),
    ]
}

var gOpenDashboard: () -> Void = {}

final class Nav: ObservableObject {
    @Published var page = Page(rawValue: UserDefaults.standard.string(forKey: "page") ?? "") ?? .overview {
        didSet { if persist { UserDefaults.standard.set(page.rawValue, forKey: "page") }; onChange(page) }
    }
    var persist = true
    var onChange: (Page) -> Void = { _ in }
}

// MARK: - shell

struct Shell: View {
    @ObservedObject var nav: Nav
    let store: Store
    @ObservedObject var perf: PerfModel
    let camera: CameraModel
    let model: Model
    let alerts: AlertCenter
    var expanded = false        // render modes: open the register table
    @Environment(\.noScroll) private var noScroll

    var body: some View {
        GeometryReader { g in
            let narrow = g.size.width < 780
            HStack(spacing: 0) {
                Sidebar(nav: nav, compact: narrow)
                Rectangle().fill(Tok.border).frame(width: 1)
                VStack(spacing: 0) {
                    if noScroll { content.frame(maxHeight: .infinity, alignment: .top) } else { ScrollView { content }.id(nav.page) }
                    ResultBar(perf: perf)
                }
                .environment(\.wide, g.size.width - (narrow ? 56 : 208) >= 720)
            }
            .frame(width: g.size.width, height: g.size.height, alignment: .top)
        }
        .foregroundStyle(Tok.foreground)
        .background(Tok.background)
        .alert("Disable BD PROCHOT?", isPresented: Binding(get: { perf.askBD != nil }, set: { if !$0 { perf.askBD = nil } }), presenting: perf.askBD) { a in
            Button("Disable (I understand)", role: .destructive) { perf.askBD = nil; perf.save(a.which, a.profile) }
            Button("Cancel", role: .cancel) { perf.askBD = nil }
        } message: { _ in Text(verbatim: bdWarning(perf.live.bdLimit)) }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tok.s4) {
            Text(nav.page.title).font(Tok.pageTitle).accessibilityAddTraits(.isHeader)
            page
        }
        .padding(Tok.s6)
        .frame(maxWidth: 1080, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .top)
    }

    @ViewBuilder private var page: some View {
        switch nav.page {
        case .overview: OverviewPage(store: store, perf: perf)
        case .processor: ProcessorPage(store: store, perf: perf)
        case .graphics: GraphicsPage(store: store, perf: perf)
        case .cooling: CoolingPage(store: store, perf: perf)
        case .battery: BatteryPage(store: store, perf: perf)
        case .memory: MemoryPage(store: store)
        case .network: NetworkPage(store: store)
        case .processes: ProcessesPage(store: store)
        case .performance: PerformancePage(model: perf, expanded: expanded)
        case .camera: CameraPage(m: camera)
        case .system: SystemPage(store: store, perf: perf)
        case .settings: SettingsPage(model: model, alerts: alerts)
        }
    }
}

private struct Sidebar: View {
    @ObservedObject var nav: Nav
    let compact: Bool
    @Environment(\.noScroll) private var noScroll
    // Scrolls when the window is shorter than the list, so Settings stays reachable.
    var body: some View {
        Group {
            if noScroll { list } else { ScrollView(.vertical, showsIndicators: false) { list } }
        }
        .frame(width: compact ? 55 : 207)
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .background(Tok.sidebar)
        .clipped()
    }
    private var list: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Page.groups, id: \.0) { g in
                if compact {
                    if g.0 != Page.groups[0].0 { Rule().padding(.vertical, Tok.s2) }
                } else {
                    Text(g.0).font(Tok.small).foregroundStyle(Tok.mutedForeground)
                        .padding(.horizontal, Tok.s2).padding(.top, g.0 == Page.groups[0].0 ? 0 : Tok.s4).padding(.bottom, Tok.s1)
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(g.1) { p in NavButton(page: p, selected: nav.page == p, compact: compact) { nav.page = p } }
            }
        }
        .padding(compact ? Tok.s2 : Tok.s3)
        .padding(.top, Tok.s1)
    }
}

private struct NavButton: View {
    let page: Page, selected: Bool, compact: Bool
    let go: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: go) {
            HStack(spacing: Tok.s2) {
                Image(systemName: page.symbol).font(.system(size: 14)).frame(width: 20)
                if !compact { Text(page.title).font(selected ? Tok.bodyMedium : Tok.body); Spacer(minLength: 0) }
            }
            .padding(.horizontal, Tok.s2)
            .frame(maxWidth: .infinity, minHeight: compact ? Tok.control : 30)
            .background(RoundedRectangle(cornerRadius: Tok.radiusMd).fill(selected ? Tok.accent : hover ? Tok.accent.opacity(0.5) : .clear))
            .contentShape(RoundedRectangle(cornerRadius: Tok.radiusMd))
            .contentShape(.focusEffect, RoundedRectangle(cornerRadius: Tok.radiusMd))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(compact ? page.title : "")
        .accessibilityLabel(page.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// What happened to the last change. Shown on every page until dismissed or replaced; a plain success clears itself.
private struct ResultBar: View {
    @ObservedObject var perf: PerfModel
    var body: some View {
        switch perf.result {
        case .none: EmptyView()
        case .working(let t): bar(t, warn: false, error: false, done: false)
        case .ok(let t): bar(t, warn: false, error: false, done: true)
        case .note(let t): bar(t, warn: true, error: false, done: true)
        case .failed(let t): bar(t, warn: false, error: true, done: true)
        }
    }
    private func bar(_ text: String, warn: Bool, error: Bool, done: Bool) -> some View {
        Banner(kind: error ? .error : warn ? .warning : .info, text: text) {
            HStack(spacing: Tok.s2) {
                if done, let u = perf.undo {
                    Button("Undo") { perf.request(u.which, u.profile) }.buttonStyle(AppButton(compact: true))
                }
                if done { Button("Dismiss") { perf.result = .none; perf.undo = nil }.buttonStyle(AppButton(kind: .ghost, compact: true)) }
            }
        }
        .padding(.horizontal, Tok.s6).padding(.vertical, Tok.s3)
        .overlay(alignment: .top) { Rule() }
    }
}

// MARK: - window

final class DashboardWindowController: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?
    let nav = Nav()
    /// called when the window becomes visible, hidden, covered or closed
    var onVisibility: () -> Void = {}
    /// false when closed, minimised or completely covered by other windows
    var isVisible: Bool { window.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false }

    func show<V: View>(_ root: () -> V) {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 760),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "HP"
            w.contentViewController = NSHostingController(rootView: root())
            (w.contentViewController as? NSHostingController<V>)?.sizingOptions = []
            w.setContentSize(NSSize(width: 1080, height: 760))
            w.contentMinSize = NSSize(width: 560, height: 440)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            w.setFrameAutosaveName("HPMainWindow")
            window = w
        }
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        onVisibility()
    }
    func windowDidChangeOcclusionState(_ n: Notification) { onVisibility() }
    func windowWillClose(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
        DispatchQueue.main.async { self.onVisibility() }
    }
}

/// True when this launch came from the login item (no window then); a launch from Finder/Dock/Launchpad opens it.
func launchedAsLoginItem() -> Bool {
    if let ev = NSAppleEventManager.shared().currentAppleEvent,
       ev.eventID == kAEOpenApplication,
       ev.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem { return true }
    // SMAppService login launches do not always carry the property; a launch within 2 minutes of boot counts too.
    return ProcessInfo.processInfo.systemUptime < 120
}

// MARK: - menus

/// The app had no menu, so Cmd+W, Cmd+C and page shortcuts did nothing.
func makeMainMenu(target: AnyObject, go: Selector) -> NSMenu {
    let main = NSMenu()
    func add(_ title: String, _ items: [NSMenuItem]) {
        let m = NSMenu(title: title); items.forEach(m.addItem)
        let i = NSMenuItem(); i.submenu = m; main.addItem(i)
    }
    func item(_ t: String, _ a: Selector?, _ k: String, _ to: AnyObject? = nil, _ tag: Int = 0) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: a, keyEquivalent: k); i.target = to; i.tag = tag; return i
    }
    let pages = Page.allCases
    add("HP", [item("About HP", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""), .separator(),
               item("Settings", go, ",", target, pages.firstIndex(of: .settings)!), .separator(),
               item("Hide HP", #selector(NSApplication.hide(_:)), "h"), item("Quit HP", #selector(NSApplication.terminate(_:)), "q")])
    add("Edit", [item("Undo", Selector(("undo:")), "z"), .separator(), item("Cut", #selector(NSText.cut(_:)), "x"),
                 item("Copy", #selector(NSText.copy(_:)), "c"), item("Paste", #selector(NSText.paste(_:)), "v"),
                 item("Select All", #selector(NSText.selectAll(_:)), "a")])
    add("View", pages.enumerated().filter { $0.element != .settings }.map { i, p in
        item(p.title, go, i < 9 ? "\(i + 1)" : "", target, i) })
    add("Window", [item("Close", #selector(NSWindow.performClose(_:)), "w"), item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])
    return main
}
