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
    @Published var selectedSourceName: String = UserDefaults.standard.string(forKey: "scan.source") ?? "" {
        didSet {
            guard selectedSourceName != oldValue else { return }
            UserDefaults.standard.set(selectedSourceName, forKey: "scan.source")
        }
    }
    @Published var alertMessage: String?
    @Published var savedURLs: [URL] = []
    @Published var hasUnsavedPages = false

    /// Prérequis à installer en dehors de l'app (pilote du scanner, Rosetta).
    @Published var requirements = Requirements.check()
    @Published var showRequirements = false
    @Published var installingRosetta = false
    @Published var rosettaInstallFailed = false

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
    var canStart: Bool { phase == .idle && scannerState != .checking && selectedSource != nil }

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
        if showRequirementsIfMissing && !requirements.allMet {
            showRequirements = true
        }
        scannerState = .checking
        scannerText = L("Recherche du scanner…")
        discoverSources { [weak self] found, problem in
            guard let self else { return }
            self.sources = found
            if !found.contains(where: { $0.name == self.selectedSourceName }) {
                self.selectedSourceName = found.first?.name ?? ""
            }
            guard self.selectedSource != nil else {
                self.scannerState = .unavailable
                self.scannerText = problem ?? L("Aucun pilote de scanner TWAIN n'est installé. Installez le pilote du fabricant (pour un Brother DSmobile : il est livré avec DSmobileCapture).")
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
        scannerState = .checking
        scannerText = L("Recherche du scanner…")
        checkSelectedSource()
    }

    private func checkSelectedSource() {
        guard let source = selectedSource else { return }
        statusEngine.run(arguments: ["status", "--source", source.name], arch: source.arch) { [weak self] event in
            guard let self else { return }
            switch event {
            case .status(_, _, let duplex):
                self.scannerState = .ready
                self.scannerText = L("%@ connecté", source.displayName)
                self.duplexAvailable = duplex
            case .failure(_, let message):
                self.scannerState = .unavailable
                self.scannerText = message
            default:
                break
            }
        }
    }

    /// Liste les pilotes chargeables en natif, puis ceux qui demandent le mode Intel.
    /// Un pilote disponible dans les deux modes est utilisé en natif.
    private func discoverSources(completion: @escaping ([ScannerSource], String?) -> Void) {
        var found: [ScannerSource] = []
        var problem: String?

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
        list(.native) { list(.intel) { completion(found, found.isEmpty ? problem : nil) } }
        #else
        list(.intel) { completion(found, found.isEmpty ? problem : nil) }
        #endif
    }

    // MARK: - Session de scan

    func startScan(mode: String, dpi: Int, duplex: Bool) {
        guard canStart, let source = selectedSource else { return }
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
        var arguments = ["scan", "--source", source.name, "--mode", mode, "--dpi", String(dpi),
                         "--wait", "60", "--out", dir.path]
        if duplex && duplexAvailable { arguments.append("--duplex") }
        scanEngine.run(arguments: arguments, arch: source.arch) { [weak self] event in
            self?.handle(event)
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
            if ["busy", "open", "offline", "hang", "no_driver", "no_source", "rosetta"].contains(code) {
                scannerState = .unavailable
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
