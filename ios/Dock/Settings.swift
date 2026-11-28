import SwiftUI
import FirebaseAuth

// Settings: the account, the printer, the station.
//
// Account: every device starts signed in anonymously (so the app works the moment it is opened). Sign-up links
// that anonymous user to an email and password, so nothing already stored changes hands. Signing out goes back to
// an anonymous user.
// Printer: an AirPrint printer on the warehouse network, chosen once. With one chosen, Print sends the documents
// straight to it; with none, Print opens the system sheet.

@MainActor
@Observable
final class Account {
    static let shared = Account()
    /// nil = no account (anonymous device user)
    var email: String?
    var busy = false
    var note: String?
    var error: String?
    @ObservationIgnored private var handle: AuthStateDidChangeListenerHandle?

    func listen() {
        guard Cloud.enabled, handle == nil else { return }
        handle = Auth.auth().addStateDidChangeListener { _, user in
            let mail = user?.isAnonymous == false ? user?.email : nil
            Task { @MainActor in Account.shared.email = mail }
        }
    }

    private func explain(_ e: Error) -> String {
        let code = AuthErrorCode(rawValue: (e as NSError).code)
        switch code {
        case .operationNotAllowed: return "Email sign-in is not switched on for this Firebase project yet."
        case .emailAlreadyInUse, .credentialAlreadyInUse: return "That email already has an account. Use Sign in."
        case .wrongPassword, .invalidCredential, .userNotFound: return "Email or password is not right."
        case .weakPassword: return "Use a password of at least 6 characters."
        case .invalidEmail: return "That does not look like an email address."
        case .networkError: return "No connection. Accounts need a connection; the rest of the app does not."
        default: return e.localizedDescription
        }
    }

    /// New account: the anonymous user this device already has becomes the account, so its data stays.
    func signUp(email: String, password: String) async {
        guard Cloud.enabled else { error = "Firebase is not configured in this build."; return }
        busy = true; error = nil; note = nil
        defer { busy = false }
        do {
            let cred = EmailAuthProvider.credential(withEmail: email, password: password)
            if let u = Auth.auth().currentUser, u.isAnonymous { _ = try await u.link(with: cred) }
            else { _ = try await Auth.auth().createUser(withEmail: email, password: password) }
            self.email = email; note = "Account created."
            log.notice("[Dock] account sign-up ok linked_anonymous=true")
        } catch { self.error = explain(error); log.error("[Dock] account sign-up failed: \((error as NSError).code)") }
    }

    func signIn(email: String, password: String) async {
        guard Cloud.enabled else { error = "Firebase is not configured in this build."; return }
        busy = true; error = nil; note = nil
        defer { busy = false }
        do {
            _ = try await Auth.auth().signIn(withEmail: email, password: password)
            self.email = email; note = "Signed in."
            log.notice("[Dock] account sign-in ok")
        } catch { self.error = explain(error); log.error("[Dock] account sign-in failed: \((error as NSError).code)") }
    }

    /// Back to an anonymous device user, so the station keeps working.
    func signOut() async {
        busy = true; error = nil
        defer { busy = false }
        do {
            try Auth.auth().signOut()
            _ = try await Auth.auth().signInAnonymously()
            email = nil; note = "Signed out. This device keeps working without an account."
            log.notice("[Dock] account sign-out ok, anonymous again")
        } catch { self.error = explain(error) }
    }
}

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
    @State private var account = Account.shared
    @State private var printer = PrinterChoice.shared
    @State private var station = Station.shared
    @State private var email = ""
    @State private var password = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let mail = account.email {
                        LabeledContent("Signed in", value: mail)
                        Button("Sign out", role: .destructive) { Task { await account.signOut() } }.disabled(account.busy)
                    } else {
                        TextField("Email", text: $email).textContentType(.username).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Password (6 characters or more)", text: $password).textContentType(.password)
                        HStack {
                            Button("Create account") { Task { await account.signUp(email: email.trimmingCharacters(in: .whitespaces), password: password) } }
                                .buttonStyle(.borderedProminent)
                            Button("Sign in") { Task { await account.signIn(email: email.trimmingCharacters(in: .whitespaces), password: password) } }
                                .buttonStyle(.bordered)
                        }
                        .disabled(account.busy || email.isEmpty || password.count < 6)
                    }
                    if let e = account.error { Text(e).font(.footnote).foregroundStyle(.orange) }
                    if let n = account.note { Text(n).font(.footnote).foregroundStyle(.green) }
                } header: { Text("Account") } footer: {
                    Text(account.email == nil ? "This device works without an account. Creating one keeps everything this device has already stored." : "Receiving on this device does not need the connection; the account only matters when it syncs.")
                }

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
        .task { account.listen() }
    }
}


// MARK: - Hands-free Settings checks (launch flags; nothing runs without them)
//
// DOCK_DEMO_SETTINGS=1                 open the Settings tab
// DOCK_DEMO_STATION_NAME="DOCK A"      set the station name, show Receiving so the header is visible
// DOCK_DEMO_PRINTER_PICKER=1           open the system printer picker for 6 s, then dismiss it
// DOCK_DEMO_ACCOUNT_EMAIL / _PASSWORD  create the account (or sign in if it exists); the password is never logged
// DOCK_DEMO_ACCOUNT_CYCLE=1            then sign out and sign in again; every step logs the uid (first 8 characters)
// Runs before DOCK_DEMO_SHIFT_AUTO, so the parcels of the shift are stored under the signed-in user.
enum SettingsDemo {
    @MainActor static func run(_ dock: Dock) async {
        let env = ProcessInfo.processInfo.environment
        func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        func uid() -> String { String((Auth.auth().currentUser?.uid ?? "none").prefix(8)) + (Auth.auth().currentUser?.isAnonymous == true ? "(anonymous)" : "(account)") }
        let mail = env["DOCK_DEMO_ACCOUNT_EMAIL"] ?? "", pw = env["DOCK_DEMO_ACCOUNT_PASSWORD"] ?? ""
        let name = env["DOCK_DEMO_STATION_NAME"] ?? ""
        guard env["DOCK_DEMO_SETTINGS"] == "1" || !mail.isEmpty || !name.isEmpty || env["DOCK_DEMO_PRINTER_PICKER"] == "1" else { return }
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
        if !mail.isEmpty, pw.count >= 6 {
            for _ in 0..<40 where Auth.auth().currentUser == nil { await pause(0.25) }
            let acc = Account.shared
            log.notice("[Dock] settings demo: account start uid=\(uid(), privacy: .public)")
            await acc.signUp(email: mail, password: pw)
            if acc.email == nil, acc.error?.contains("already has an account") == true {
                log.notice("[Dock] settings demo: the account exists, signing in")
                await acc.signIn(email: mail, password: pw)
            }
            await pause(2)
            log.notice("[Dock] settings demo: account after sign-up uid=\(uid(), privacy: .public) signed_in=\(acc.email != nil) message=\(acc.note ?? acc.error ?? "-", privacy: .public)")
            if env["DOCK_DEMO_ACCOUNT_CYCLE"] == "1", acc.email != nil {
                await pause(3)
                await acc.signOut(); await pause(2)
                log.notice("[Dock] settings demo: after sign-out uid=\(uid(), privacy: .public) message=\(acc.note ?? acc.error ?? "-", privacy: .public)")
                await pause(3)
                await acc.signIn(email: mail, password: pw); await pause(2)
                log.notice("[Dock] settings demo: after sign-in uid=\(uid(), privacy: .public) signed_in=\(acc.email != nil) message=\(acc.note ?? acc.error ?? "-", privacy: .public)")
            }
            await pause(4)
        }
        log.notice("[Dock] settings demo done")
    }
}
