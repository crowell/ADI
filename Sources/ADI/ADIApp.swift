import SwiftUI

@main
@MainActor
struct ADIApp: App {
    @State private var model: Workspace
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        LegacyPreferences.importOnce()
        _model = State(initialValue: Workspace())
    }

    var body: some Scene {
        Window("ADI", id: "workspace") {
            MainView(model: model)
        }
        .defaultSize(width: 1360, height: 840)
        .commands { AppMenus(model: model) }
    }
}

enum LegacyPreferences {
    // Import only settings owned by the workspace. Clearing the recent list
    // or resetting the desktop later should stick across launches.
    static func importOnce(into defaults: UserDefaults = .standard, from domain: String = "dev.r2ida.R2IDA") {
        let flag = "importedWorkspacePreferences"
        guard !defaults.bool(forKey: flag) else { return }
        if let previous = defaults.persistentDomain(forName: domain) {
            func copy(_ value: Any?, to key: String) {
                if let value, defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
            }
            copy(previous["recentFiles"] as? [String], to: "recentFiles")
            copy(previous["savedDesktop"] as? Data, to: "savedDesktop")
            let prefix = "NSWindow Frame R2IDA."
            for (key, value) in previous where key.hasPrefix(prefix) {
                let panel = String(key.dropFirst(prefix.count))
                let title = panel == "IDA View-A" ? Subview.disassembly.rawValue : panel
                copy(value as? String, to: "NSWindow Frame ADI.\(title)")
            }
        }
        defaults.set(true, forKey: flag)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct AppMenus: Commands {
    @Bindable var model: Workspace

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About ADI") {
                NSApp.orderFrontStandardAboutPanel(options: AboutADI.options())
            }
        }
        CommandGroup(replacing: .newItem) {
            Button("Open…") { model.chooseFile() }.keyboardShortcut("o")
            Menu("Open Recent") {
                ForEach(model.recents, id: \.self) { path in
                    Button(path) { model.open(URL(filePath: path)) }
                }
            }.disabled(model.recents.isEmpty)
            if let sample = Workspace.sample {
                Button("Open WordCount Example") { model.open(sample) }
            }
            Divider()
            Button("Save radare2 Project As…") { model.saveAs() }.keyboardShortcut("s").disabled(!model.active)
            Button("Save ADI Database As…") { model.saveAs(legacy: true) }
                .keyboardShortcut("s", modifiers: [.command, .shift]).disabled(!model.active)
            Button("Close File") { model.closeFile() }.keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(!model.active)
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Group {
                Button("Rename…") { model.perform(.rename) }.disabled(!model.canRename)
                Button("Set Type…") { model.perform(.setType) }.disabled(!model.canSetType)
                Button("Set Struct Type…") { model.showStructTypes(variable: model.selectedVariable) }
                    .disabled(model.tab != .pseudo || model.function == nil || !model.canEditPseudocode)
                Button("Add Type…") { model.addLocalType() }.keyboardShortcut("i", modifiers: .control)
                Button("Parse Declarations…") { model.presentTypeDialog(.parse, source: "") }
                Button("Enter Comment…") { model.perform(.comment) }
                Button("Copy Address") { model.perform(.copyAddress) }.keyboardShortcut("c", modifiers: [.command, .shift])
            }.disabled(!model.active)
        }
        CommandMenu("Jump") {
            Group {
                Button("Jump to Address…") { model.perform(.jump) }.keyboardShortcut("j")
                Button("Jump to Entry") { if let entry = model.info?.entry { model.navigate(to: entry) } }
                Button("List Cross References…") { model.perform(.xrefs) }
                Divider()
                Button("Jump Back") { model.move(forward: false) }.keyboardShortcut("[").disabled(model.history.previous.isEmpty)
                Button("Jump Forward") { model.move(forward: true) }.keyboardShortcut("]").disabled(model.history.next.isEmpty)
            }.disabled(!model.active)
        }
        CommandMenu("Search") {
            Group {
                Button("Find…") { model.find() }.keyboardShortcut("f")
                Button("Find Next") { model.findNext() }.keyboardShortcut("g")
                Button("Find Previous") { model.findNext(previous: true) }.keyboardShortcut("g", modifiers: [.shift, .command])
                Divider()
                Button("Filter Functions") { model.reveal(.functions); model.focusFilter += 1 }
                    .keyboardShortcut("f", modifiers: [.shift, .command])
            }.disabled(!model.active)
        }
        CommandGroup(before: .toolbar) {
            Group {
                Menu("Open Subviews") {
                    ForEach(Subview.allCases) { tab in
                        Button(tab.rawValue) { model.show(tab) }
                    }
                }
                Button("Local Types") { model.show(.types) }.keyboardShortcut(.functionKey(1), modifiers: .shift)
                Button("Close Tab") { model.closeTab(model.tab) }.keyboardShortcut("w", modifiers: [.command, .option])
                Button("Switch Graph / Text View") { model.perform(.toggleGraph) }
                Button("Decompile Function") { model.perform(.decompile) }
                    .keyboardShortcut(KeyEquivalent(Character(UnicodeScalar(NSF5FunctionKey)!)), modifiers: [])
                Divider()
                Toggle("Functions", isOn: Binding(get: { model.showFunctions }, set: { model.setVisible(.functions, $0) }))
                Toggle("Graph Overview", isOn: Binding(get: { model.showMap }, set: { model.setVisible(.overview, $0) }))
                Toggle("Output", isOn: Binding(get: { model.showOutput }, set: { model.setVisible(.output, $0) }))
                Button("r2ai Chat") { model.reveal(.ai) }.keyboardShortcut("l", modifiers: [.command, .shift])
                Button("Focus Command Line") { model.reveal(.output); model.focusConsole += 1 }
                    .keyboardShortcut("l")
                Divider()
                Button("Zoom In") { model.changeZoom(1) }.keyboardShortcut("=")
                Button("Zoom Out") { model.changeZoom(-1) }.keyboardShortcut("-")
                Button("Fit Graph / Reset Font") { model.changeZoom(0) }.keyboardShortcut("0")
                Divider()
            }.disabled(!model.active)
        }
        DebugMenu(model: model)
        CommandMenu("Options") {
            Menu("Decompiler") { DecompilerChoices(model: model) }.disabled(!model.active)
            Divider()
            Toggle("Show Navigation Legend", isOn: $model.showLegend)
            Toggle("Show Instruction Bytes", isOn: $model.showBytes)
            Toggle("Combine ARM64 ADRP + ADD into ADRL", isOn: $model.combineAddresses)
                .disabled(model.info?.arch != "arm64" && model.info?.arch != "aarch64")
            Button("Restore Default Layout") { model.resetDesktop() }.disabled(!model.active)
        }
        CommandGroup(before: .windowArrangement) {
            Group {
                Button(model.dock.site(of: .view(model.tab)) == .floating ? "Dock Current Tab" : "Float Current Tab") {
                    model.toggleFloating(.view(model.tab))
                }.keyboardShortcut("d", modifiers: [.command, .shift])
                Menu("Dock Current Tab To") {
                    ForEach(DockSite.allCases, id: \.self) { site in
                        Button(site.rawValue) { model.place(.view(model.tab), at: site) }
                    }
                }
                Button("Save Desktop") { model.saveDesktop() }
                Button("Restore Saved Desktop") { model.restoreDesktopIfSaved(); model.refresh() }
                Button("Restore Default Desktop") { model.resetDesktop() }
                Divider()
            }.disabled(!model.active)
        }
        CommandGroup(replacing: .help) {
            Button("ADI Keyboard Shortcuts") { model.dialog = .shortcuts }.keyboardShortcut("/")
        }
    }
}
