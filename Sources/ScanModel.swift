import AppKit
import Combine

struct ScannedPage: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    var width: Int
    var height: Int
    var dpi: Double
    var revision = 0
    var thumbnail: NSImage?

    static func == (a: ScannedPage, b: ScannedPage) -> Bool {
        a.id == b.id && a.revision == b.revision
    }
}

/// État de l'application. Utilisé uniquement depuis le thread principal.
final class ScanModel: ObservableObject {
    static let shared = ScanModel()

    enum Phase: Equatable {
        case idle
        case opening       // connexion au scanner
        case waitingPaper  // attend la première feuille
        case scanning      // première feuille en cours
        case waitingNext   // au moins une page reçue, le scanner attend la suivante
        case stopping
    }

    enum ScannerState: Equatable {
        case unknown, checking, ready, unavailable
        case needsAuthorization   // moteur natif : étape administrateur à faire
    }

    @Published var pages: [ScannedPage] = []
    @Published var selectedID: UUID?
    @Published var phase: Phase = .idle
    @Published var statusText = L("Insérez une feuille puis cliquez sur Scanner.")
    @Published var scannerState: ScannerState = .unknown
    @Published var scannerText = L("Scanner non vérifié")
    @Published var duplexAvailable = true
    /// Scanners utilisables : un par pilote TWAIN installé.
    @Published var sources: [ScannerSource] = []
    @Published var selectedSourceName: String = UserDefaults.standard.string(forKey: "scan.source") ?? ""

    /// Le scanner que l'utilisateur a choisi en dernier. Mémorisé à part de la
    /// sélection courante : débrancher le scanner ne doit pas faire oublier ce choix.
    private var preferredSourceName: String {
        get { UserDefaults.standard.string(forKey: "scan.source") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "scan.source") }
    }
    @Published var alertMessage: String?
    @Published var savedURLs: [URL] = []
    @Published var hasUnsavedPages = false

    /// Prérequis à installer en dehors de l'app (pilote du scanner, Rosetta).
    @Published var requirements = Requirements.check()
    @Published var showRequirements = false
    @Published var installingRosetta = false
    @Published var rosettaInstallFailed = false
    @Published var authorizing = false
    /// Service d'autorisation facultatif du moteur natif (évite le mot de passe à chaque branchement).
    @Published var serviceState = NativeService.state

    private let scanEngine = ScanEngine()
    private let statusEngine = ScanEngine()
    private let listEngine = ScanEngine()
    private let workRoot: URL
    private var sessionNumber = 0
    private var sessionPages = 0

    private static let workPrefix = "ScannerApp-pages-"

    private init() {
        let tmp = FileManager.default.temporaryDirectory
        // Les scans temporaires d'une session précédente ne doivent pas traîner sur le disque.
        if let leftovers = try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
            for url in leftovers where url.lastPathComponent.hasPrefix(Self.workPrefix) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        workRoot = tmp.appendingPathComponent(Self.workPrefix + UUID().uuidString)
        try? FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
    }

    var isBusy: Bool { phase != .idle }
    var canStart: Bool {
        phase == .idle && scannerState != .checking && scannerState != .needsAuthorization
            && !authorizing && selectedSource != nil
    }

    var selectedSource: ScannerSource? {
        sources.first { $0.name == selectedSourceName }
    }

    var selectedPage: ScannedPage? {
        pages.first { $0.id == selectedID }
    }

    // MARK: - État du scanner

    /// Recherche les pilotes installés, puis interroge le scanner choisi.
    /// `showRequirementsIfMissing` : ouvrir la fenêtre « Prérequis » s'il manque quelque chose.
    func refreshScannerStatus(showRequirementsIfMissing: Bool = false) {
        guard phase == .idle, scannerState != .checking else { return }
        requirements = Requirements.check()
        serviceState = NativeService.state
        // Pas de fenêtre au lancement pour qui utilise le moteur natif : il n'a rien
        // à installer, son scanner est simplement débranché.
        if showRequirementsIfMissing && !requirements.allMet && preferredSourceName != ScannerSource.nativeDS720D.name {
            showRequirements = true
        }
        scannerState = .checking
        scannerText = L("Recherche du scanner…")
        discoverSources { [weak self] found, problem in
            guard let self else { return }
            self.sources = found
            let preferred = self.preferredSourceName
            if found.contains(where: { $0.name == preferred }) {
                self.selectedSourceName = preferred
            } else if !found.contains(where: { $0.name == self.selectedSourceName }) {
                self.selectedSourceName = found.first?.name ?? ""
                if preferred.isEmpty { self.preferredSourceName = self.selectedSourceName }
            }
            guard self.selectedSource != nil else {
                self.scannerState = .unavailable
                self.scannerText = self.requirements.driverInstalled
                    ? (problem ?? L("Scanner introuvable. Vérifiez qu'il est branché et allumé."))
                    : L("Aucun scanner détecté. Branchez un DS-720D, ou installez le pilote de votre scanner Brother.")
                return
            }
            self.checkSelectedSource()
        }
    }

    /// Bouton « Vérifier à nouveau » de la fenêtre « Prérequis ».
    func recheckRequirements() {
        requirements = Requirements.check()
        if requirements.allMet { showRequirements = false }
        refreshScannerStatus()
    }

    func installRosetta() {
        guard !installingRosetta else { return }
        installingRosetta = true
        rosettaInstallFailed = false
        Requirements.installRosetta { [weak self] succeeded in
            guard let self else { return }
            self.installingRosetta = false
            self.rosettaInstallFailed = !succeeded
            self.recheckRequirements()
        }
    }

    /// L'utilisateur a choisi un autre scanner dans la liste.
    func selectSource(_ name: String) {
        guard phase == .idle, scannerState != .checking, name != selectedSourceName else { return }
        selectedSourceName = name
        preferredSourceName = name
        scannerState = .checking
        scannerText = L("Recherche du scanner…")
        checkSelectedSource()
    }

    /// Vrai si le scanner choisi passe par le pilote Brother alors que le DS-720D
    /// est réservé au moteur natif. Lancer le pilote dans cet état ferait apparaître
    /// sa fenêtre « Initialize failed » et le laisserait bloqué.
    private func blockedByNativeReservation(_ source: ScannerSource) -> Bool {
        source.isBrotherDS720DDriver && NativeService.scannerReservedForNativeEngine
    }

    private var waitingForMacOSText: String {
        L("En attente de macOS… Si une demande d'accès s'affiche, répondez-y pour continuer.")
    }

    private var nativeReservationMessage: String {
        L("Le scanner est réservé au moteur sans pilote Brother. Pour utiliser le pilote Brother, débranchez puis rebranchez le scanner.")
    }

    private func checkSelectedSource() {
        guard let source = selectedSource else { return }
        if blockedByNativeReservation(source) {
            scannerState = .unavailable
            scannerText = nativeReservationMessage
            return
        }
        let arguments = source.isNative ? ["status"] : ["status", "--source", source.name]
        if source.isNative {
            // Pas de réponse rapide : macOS attend probablement que l'utilisateur
            // réponde à sa demande d'accès. On le dit au lieu de paraître bloqué.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.scannerState == .checking, self.statusEngine.isRunning,
                      self.selectedSource?.isNative == true else { return }
                self.scannerText = self.waitingForMacOSText
            }
        }
        statusEngine.run(arguments: arguments, arch: source.arch, tool: source.tool) { [weak self] event in
            guard let self else { return }
            switch event {
            case .status(_, _, let duplex):
                self.scannerState = .ready
                self.scannerText = L("%@ connecté", source.displayName)
                self.duplexAvailable = duplex
            case .failure(let code, let message):
                self.scannerState = code == "needs_prepare" ? .needsAuthorization : .unavailable
                self.scannerText = message
            default:
                break
            }
        }
    }

    /// Étape administrateur du moteur natif : macOS demande le mot de passe, puis
    /// l'outil détache le pilote de stockage du scanner. Rien d'autre n'est fait
    /// avec ces droits, et l'effet cesse au débranchement du scanner.
    func authorizeNativeScanner() {
        runNativeToolAsAdministrator(
            command: "prepare", expecting: "prepared",
            prompt: L("Brother Portable Scanner doit libérer le scanner DS-720D du pilote de stockage de macOS."),
            failure: L("L'autorisation a échoué. Débranchez puis rebranchez le scanner et réessayez."))
    }

    /// Installe le service d'autorisation : un seul mot de passe, puis plus aucun.
    func installAuthorizationService() {
        runNativeToolAsAdministrator(
            command: "install-service", expecting: "service_installed",
            prompt: L("Brother Portable Scanner va installer son service d'autorisation pour le scanner DS-720D."),
            failure: L("Le service d'autorisation n'a pas pu être installé. Rien n'a été modifié."))
    }

    func uninstallAuthorizationService() {
        runNativeToolAsAdministrator(
            command: "uninstall-service", expecting: "service_removed",
            prompt: L("Brother Portable Scanner va désinstaller son service d'autorisation."),
            failure: L("Le service d'autorisation n'a pas pu être désinstallé."))
    }

    /// Lance une commande fixe du moteur natif avec les droits administrateur.
    /// C'est macOS qui demande le mot de passe ; l'app ne le voit jamais.
    private func runNativeToolAsAdministrator(command: String, expecting marker: String, prompt: String, failure: String) {
        guard !authorizing, phase == .idle else { return }
        authorizing = true
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "on run argv",
            "-e", "do shell script (quoted form of item 1 of argv) & \" \" & (item 2 of argv) with prompt (item 3 of argv) with administrator privileges",
            "-e", "end run",
            "--", ScanEngine.helperURL(.native).path, command, prompt,
        ]
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.terminationHandler = { [weak self] finished in
            let text = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let problem = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let succeeded = finished.terminationStatus == 0 && text.contains("\"" + marker + "\"")
            // -128 : l'utilisateur a fermé la demande de mot de passe. Ce n'est pas une erreur.
            let cancelled = problem.contains("-128")
            DispatchQueue.main.async {
                guard let self else { return }
                self.authorizing = false
                if !succeeded && !cancelled { self.alertMessage = failure }
                self.serviceState = NativeService.state
                self.scannerState = .unknown
                self.refreshScannerStatus()
            }
        }
        do {
            try process.run()
        } catch {
            authorizing = false
            alertMessage = failure
        }
    }

    /// Liste les pilotes chargeables en natif, puis ceux qui demandent le mode Intel.
    /// Un pilote disponible dans les deux modes est utilisé en natif.
    /// Quand un DS-720D est branché, le moteur natif le prend en charge et remplace
    /// l'entrée du pilote Brother : un seul scanner dans la liste, sans rien de Brother.
    private func discoverSources(completion: @escaping ([ScannerSource], String?) -> Void) {
        var found: [ScannerSource] = []
        var problem: String?
        let nativeCapable = requirements.nativeCapable
        let finish: () -> Void = {
            var all = found
            if nativeCapable {
                if !ScannerSource.showsBrotherDriverForDS720D {
                    all.removeAll { $0.isBrotherDS720DDriver }
                }
                all.insert(.nativeDS720D, at: 0)
            }
            completion(all, all.isEmpty ? problem : nil)
        }

        func list(_ arch: HelperArch, then next: @escaping () -> Void) {
            listEngine.run(arguments: ["list"], arch: arch) { event in
                switch event {
                case .sources(let names):
                    for name in names where !found.contains(where: { $0.name == name }) {
                        found.append(ScannerSource(name: name, arch: arch))
                    }
                    next()
                case .failure(_, let message):
                    problem = message
                    next()
                default:
                    break
                }
            }
        }

        #if arch(arm64)
        list(.native) { list(.intel) { finish() } }
        #else
        list(.intel) { finish() }
        #endif
    }

    // MARK: - Session de scan

    func startScan(mode: String, dpi: Int, duplex: Bool) {
        guard canStart, let source = selectedSource else { return }
        if blockedByNativeReservation(source) {
            scannerState = .unavailable
            scannerText = nativeReservationMessage
            alertMessage = nativeReservationMessage
            return
        }
        sessionNumber += 1
        sessionPages = 0
        let dir = workRoot.appendingPathComponent("session-\(sessionNumber)")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            alertMessage = L("Impossible de préparer le dossier temporaire : %@", error.localizedDescription)
            return
        }

        phase = .opening
        statusText = L("Connexion au scanner…")
        var arguments = ["scan", "--mode", mode, "--dpi", String(dpi), "--wait", "60", "--out", dir.path]
        if !source.isNative { arguments += ["--source", source.name] }
        if duplex && duplexAvailable { arguments.append("--duplex") }
        scanEngine.run(arguments: arguments, arch: source.arch, tool: source.tool) { [weak self] event in
            self?.handle(event)
        }
        if source.isNative {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.phase == .opening, self.scanEngine.isRunning else { return }
                self.statusText = self.waitingForMacOSText
            }
        }
    }

    func stopScan() {
        guard isBusy, phase != .stopping else { return }
        phase = .stopping
        statusText = L("Arrêt en cours…")
        scanEngine.stop()
    }

    func shutdown() {
        scanEngine.killNow()
        statusEngine.killNow()
        listEngine.killNow()
        try? FileManager.default.removeItem(at: workRoot)
    }

    private func handle(_ event: ScanEvent) {
        switch event {
        case .opening:
            break
        case .waitingPaper:
            if phase != .stopping {
                phase = .waitingPaper
                statusText = L("Insérez une feuille dans le scanner…")
            }
        case .scanning:
            scannerState = .ready
            if let source = selectedSource { scannerText = L("%@ connecté", source.displayName) }
            if phase != .stopping {
                phase = .scanning
                statusText = L("Numérisation en cours…")
            }
        case .page(let url, let width, let height, let dpi, _):
            var page = ScannedPage(url: url, width: width, height: height, dpi: dpi)
            page.thumbnail = Exporter.thumbnail(for: url, maxPixel: 320)
            pages.append(page)
            selectedID = page.id
            sessionPages += 1
            hasUnsavedPages = true
            savedURLs = []
            if phase != .stopping {
                phase = .waitingNext
                statusText = LPlural(sessionPages,
                                     one: "1 page reçue. Insérez la feuille suivante, ou cliquez sur Terminer.",
                                     many: "%d pages reçues. Insérez la feuille suivante, ou cliquez sur Terminer.")
            }
        case .done(let count, _):
            phase = .idle
            statusText = count == 0 ? L("Aucune page numérisée.") : addedLabel(count)
        case .failure(let code, let message):
            let wasStopping = phase == .stopping
            phase = .idle
            if code == "cancelled" || (wasStopping && code == "exit") {
                statusText = sessionPages > 0 ? addedLabel(sessionPages) : L("Scan annulé.")
                return
            }
            if code == "no_paper" {
                statusText = L("Aucune feuille détectée. Insérez une feuille puis cliquez sur Scanner.")
            } else {
                statusText = sessionPages > 0
                    ? LPlural(sessionPages,
                              one: "Session interrompue. 1 page conservée.",
                              many: "Session interrompue. %d pages conservées.")
                    : L("Le scan a échoué.")
            }
            if ["busy", "open", "offline", "hang", "no_driver", "no_source", "rosetta", "in_use", "usb", "locked"].contains(code) {
                scannerState = .unavailable
                scannerText = message
            } else if code == "needs_prepare" {
                scannerState = .needsAuthorization
                scannerText = message
            }
            alertMessage = message
        case .status, .sources:
            break
        }
    }

    private func addedLabel(_ n: Int) -> String {
        LPlural(n, one: "Terminé : 1 page ajoutée.", many: "Terminé : %d pages ajoutées.")
    }

    // MARK: - Pages

    func delete(_ id: UUID) {
        guard let index = pages.firstIndex(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(at: pages[index].url)
        pages.remove(at: index)
        if selectedID == id {
            selectedID = pages.indices.contains(index) ? pages[index].id : pages.last?.id
        }
        if pages.isEmpty { hasUnsavedPages = false }
        savedURLs = []
    }

    func move(from source: IndexSet, to destination: Int) {
        pages.move(fromOffsets: source, toOffset: destination)
        hasUnsavedPages = !pages.isEmpty
        savedURLs = []
    }

    func rotate(_ id: UUID, clockwise: Bool) {
        guard let index = pages.firstIndex(where: { $0.id == id }) else { return }
        let page = pages[index]
        do {
            let size = try Exporter.rotate(url: page.url, clockwise: clockwise, dpi: page.dpi)
            pages[index].width = size.width
            pages[index].height = size.height
            pages[index].thumbnail = Exporter.thumbnail(for: page.url, maxPixel: 320)
            pages[index].revision += 1
            hasUnsavedPages = true
            savedURLs = []
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func clearPages() {
        for page in pages { try? FileManager.default.removeItem(at: page.url) }
        pages.removeAll()
        selectedID = nil
        hasUnsavedPages = false
        savedURLs = []
        statusText = L("Insérez une feuille puis cliquez sur Scanner.")
    }

    // MARK: - Enregistrement

    func save(format: ExportFormat, folder: URL, baseName: String) {
        do {
            let urls = try Exporter.export(pages: pages, format: format, folder: folder, baseName: baseName)
            savedURLs = urls
            hasUnsavedPages = false
            statusText = urls.count == 1
                ? L("Enregistré : %@", urls[0].lastPathComponent)
                : L("Enregistré : %d fichiers dans « %@ ».", urls.count, folder.lastPathComponent)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func revealSaved() {
        guard !savedURLs.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(savedURLs)
    }
}
