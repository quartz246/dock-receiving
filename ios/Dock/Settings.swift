import SwiftUI

// Settings: the printer and the station. There is no account and no sign-in: every device is an anonymous
// Firebase user, so the station works the moment the app is opened.

@MainActor
@Observable
final class PrinterChoice {
    static let shared = PrinterChoice()
    var name: String? = UserDefaults.standard.string(forKey: "printer.name")
    var url: URL? = UserDefaults.standard.url(forKey: "printer.url")
    var note: String?
    @ObservationIgnored var picker: UIPrinterPickerController?

    /// The system printer picker: lists the AirPrint printers on the network this device is on.
    func choose() {
        let picker = UIPrinterPickerController(initiallySelectedPrinter: url.map { UIPrinter(url: $0) })
        self.picker = picker
        picker.present(animated: true) { [weak self] c, picked, err in
            guard let self else { return }
            self.picker = nil
            if let err { self.note = err.localizedDescription; return }
            guard picked, let p = c.selectedPrinter else { return }
            self.url = p.url; self.name = p.displayName
            UserDefaults.standard.set(p.url, forKey: "printer.url"); UserDefaults.standard.set(p.displayName, forKey: "printer.name")
            self.note = "Documents now print straight to this printer."
            log.notice("[Dock] printer chosen")
        }
    }

    func forget() {
        url = nil; name = nil; note = nil
        UserDefaults.standard.removeObject(forKey: "printer.url"); UserDefaults.standard.removeObject(forKey: "printer.name")
    }

    /// Is the chosen printer reachable right now?
    func check() {
        guard let url else { return }
        note = "Checking…"
        UIPrinter(url: url).contactPrinter { ok in Task { @MainActor in PrinterChoice.shared.note = ok ? "Printer is reachable." : "Printer did not answer. Is this device on the warehouse network?" } }
    }
}

enum StationSettings {
    static var name: String {
        get { UserDefaults.standard.string(forKey: "station.name") ?? "STATION 01" }
        set { UserDefaults.standard.set(newValue, forKey: "station.name") }
    }
}

struct SettingsView: View {
    let dock: Dock
    @State private var printer = PrinterChoice.shared
    @State private var station = Station.shared

    var body: some View {
        NavigationStack {
            Form {
                WarehouseSection()

                Section {
                    if let n = printer.name {
                        LabeledContent("Printer", value: n)
                        Button("Check the printer") { printer.check() }
                        Button("Choose another printer") { printer.choose() }
                        Button("Forget this printer", role: .destructive) { printer.forget() }
                    } else {
                        Button { printer.choose() } label: { Label("Choose a printer", systemImage: "printer.fill") }
                    }
                    if let n = printer.note { Text(n).font(.footnote).foregroundStyle(.secondary) }
                } header: { Text("Printer on the warehouse network") } footer: {
                    Text("AirPrint over the local network: no internet needed. With a printer chosen, Print sends the documents straight to it.")
                }

                Section {
                    LabeledContent("Queue", value: Cloud.enabled ? "Firestore" : "not configured")
                    if let last = station.printNote.values.first { Text(last).font(.footnote).foregroundStyle(.secondary) }
                } header: { Text("Print station") } footer: {
                    Text("Print station queues the documents in Firestore. With no connection the queue waits on this device and syncs later.")
                }

                Section("Receiving station") {
                    TextField("Station name", text: Bindable(station).stationName).textInputAutocapitalization(.characters)
                    LabeledContent("Sent to the cloud at receiving", value: "\(station.cloudCallsAtReceiving)")
                    LabeledContent("On-device model", value: dock.deviceReady ? "ready" : "not available")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}


// MARK: - Hands-free Settings checks (launch flags; nothing runs without them)
//
// DOCK_DEMO_SETTINGS=1                 open the Settings tab
// DOCK_DEMO_STATION_NAME="DOCK A"      set the station name, show Receiving so the header is visible
// DOCK_DEMO_PRINTER_PICKER=1           open the system printer picker for 6 s, then dismiss it
// DOCK_DEMO_WAREHOUSE_SHOW=1           show the warehouse code card for 6 s (starts a warehouse if the device has none);
//                                      the log has the code's length only. The QR on screen IS the secret: do not publish the take.
// DOCK_DEMO_WAREHOUSE_JOIN=<code>      join that warehouse; logs the id prefix and the stock count before and after
// DOCK_DEMO_WAREHOUSE_ROTATE=1         replace the code; logs the prefixes and the number of documents moved
// DOCK_DEMO_WAREHOUSE_LEAVE=1          back to the demo warehouse
// Runs before DOCK_DEMO_SHIFT_AUTO.
enum SettingsDemo {
    @MainActor static func run(_ dock: Dock) async {
        let env = ProcessInfo.processInfo.environment
        func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        let name = env["DOCK_DEMO_STATION_NAME"] ?? ""
        guard env["DOCK_DEMO_SETTINGS"] == "1" || !name.isEmpty || env["DOCK_DEMO_PRINTER_PICKER"] == "1" || env.keys.contains(where: { $0.hasPrefix("DOCK_DEMO_WAREHOUSE_") }) else { return }
        await pause(2)
        dock.tab = 4
        log.notice("[Dock] settings demo: Settings tab opened")
        await pause(3)
        if !name.isEmpty {
            Station.shared.stationName = name
            log.notice("[Dock] settings demo: station name set to \(name, privacy: .public)")
            await pause(2)
            dock.tab = 0; await pause(4)          // the Receiving header shows the new name
            dock.tab = 4; await pause(1.5)
        }
        if env["DOCK_DEMO_PRINTER_PICKER"] == "1" {
            PrinterChoice.shared.choose()
            log.notice("[Dock] settings demo: printer picker opened")
            await pause(6)
            PrinterChoice.shared.picker?.dismiss(animated: true)
            await pause(1.5)
            log.notice("[Dock] settings demo: printer picker closed, chosen=\(PrinterChoice.shared.name ?? "none", privacy: .public)")
        }
        let link = WarehouseLink.shared
        func stock() async -> Int { await pause(4); return Inventory.shared.stock.count }
        if let c = env["DOCK_DEMO_WAREHOUSE_JOIN"], !c.isEmpty {
            let n0 = Inventory.shared.stock.count, before = link.prefix
            let ok = await link.join(c)
            let n1 = await stock()
            log.notice("[Dock] settings demo: warehouse join ok=\(ok) before=\(before, privacy: .public) stock_before=\(n0) after=\(link.prefix, privacy: .public) stock_after=\(n1) message=\(link.note ?? link.error ?? "-", privacy: .public)")
        }
        if env["DOCK_DEMO_WAREHOUSE_SHOW"] == "1" {
            if link.code == nil { await link.create() }
            link.showCode = true
            let n1 = await stock()
            log.notice("[Dock] settings demo: warehouse code shown id=\(link.prefix, privacy: .public) code_length=\(link.code?.count ?? 0) stock=\(n1) message=\(link.note ?? link.error ?? "-", privacy: .public)")
            await pause(6)
            link.showCode = false
        }
        if env["DOCK_DEMO_WAREHOUSE_ROTATE"] == "1" {
            let before = link.prefix
            await link.rotate()
            let n1 = await stock()
            log.notice("[Dock] settings demo: warehouse rotate before=\(before, privacy: .public) after=\(link.prefix, privacy: .public) stock_after=\(n1) message=\(link.note ?? link.error ?? "-", privacy: .public)")
        }
        if env["DOCK_DEMO_WAREHOUSE_LEAVE"] == "1" {
            let before = link.prefix
            link.leave()
            let n1 = await stock()
            log.notice("[Dock] settings demo: warehouse leave before=\(before, privacy: .public) after=\(link.prefix, privacy: .public) stock_after=\(n1)")
        }
        log.notice("[Dock] settings demo done")
    }
}
