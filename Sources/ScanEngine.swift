import Foundation

/// Architecture dans laquelle lancer le moteur de scan.
/// Un pilote TWAIN ne se charge que dans un processus de la même architecture que lui.
enum HelperArch: String {
    case native   // celle du Mac (Apple Silicon ou Intel)
    case intel    // x86_64 ; sous Rosetta sur un Mac Apple Silicon
}

/// Les deux moteurs de scan embarqués dans l'app.
enum HelperTool: String {
    case twain = "twainscan"    // passe par le pilote TWAIN du fabricant
    case native = "novascan"    // parle directement au Brother DS-720D, sans pilote
}

/// Un scanner utilisable : un pilote TWAIN installé, ou le moteur natif.
struct ScannerSource: Identifiable, Equatable {
    let name: String        // nom exact du pilote, tel que TWAIN le donne
    let arch: HelperArch
    var tool: HelperTool = .twain
    var id: String { name }

    /// Le DS-720D piloté sans aucun logiciel Brother (moteur natif).
    static let nativeDS720D = ScannerSource(name: "native:DS-720D", arch: .native, tool: .native)

    /// Préférence cachée : proposer aussi le pilote Brother pour le DS-720D, en secours.
    ///   defaults write io.github.10yar.BrotherPortableScanner engine.showBrotherDriver -bool YES
    static var showsBrotherDriverForDS720D: Bool {
        UserDefaults.standard.bool(forKey: "engine.showBrotherDriver")
    }

    /// Vrai pour le pilote Brother du DS-720D (que le moteur natif remplace).
    var isBrotherDS720DDriver: Bool { !isNative && name.uppercased().contains("DS-720D") }

    var isNative: Bool { tool == .native }

    /// Nom affiché : sans le suffixe technique « TWAIN ».
    var displayName: String {
        if isNative { return "Brother DS-720D" }
        // Affiché seulement avec la préférence de secours : il faut distinguer les deux.
        if isBrotherDS720DDriver && Self.showsBrotherDriverForDS720D { return L("Brother DS-720D (pilote Brother)") }
        var text = name
        for suffix in [" TWAIN", " Twain", " twain"] where text.hasSuffix(suffix) {
            text = String(text.dropLast(suffix.count))
        }
        return text.trimmingCharacters(in: .whitespaces)
    }
}

/// Événements émis par l'outil `twainscan` (une ligne « @@SCAN {json} » chacun).
enum ScanEvent {
    case sources(names: [String])
    case opening
    case waitingPaper
    case scanning
    case status(name: String, paperLoaded: Bool?, duplex: Bool)
    case page(url: URL, width: Int, height: Int, dpi: Double, bitsPerPixel: Int)
    case done(pages: Int, stopped: Bool)
    case failure(code: String, message: String)
}

/// Lance l'outil de scan (binaire universel) et traduit sa sortie en événements.
///
/// Garanties : les événements arrivent sur le thread principal, et chaque
/// lancement se termine par exactement un `.done` ou un `.failure`.
final class ScanEngine {
    private var process: Process?
    private var buffer = Data()
    private var finished = true
    private var runID = 0
    private var watchdog: DispatchWorkItem?
    private let parseQueue = DispatchQueue(label: "scannerapp.engine.parse")

    /// Délai maximal sans nouvelle du moteur pendant l'ouverture du scanner.
    /// Moteur natif : macOS peut afficher une demande d'accès (« volume amovible »)
    /// qui bloque le moteur tant que l'utilisateur n'a pas répondu. Il ne faut pas
    /// le couper pendant ce temps, d'où un délai bien plus long.
    private var openTimeout: TimeInterval { tool == .native ? 180 : 25 }

    var isRunning: Bool { process?.isRunning ?? false }

    static func helperURL(_ tool: HelperTool) -> URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/" + tool.rawValue)
    }

    /// Le moteur en cours : le moteur natif doit finir sa feuille avant de s'arrêter.
    private var tool: HelperTool = .twain

    /// Vrai si ce Mac peut exécuter du code Intel (Mac Intel, ou Rosetta installé).
    static var canRunIntel: Bool {
        #if arch(arm64)
        return FileManager.default.fileExists(atPath: "/Library/Apple/usr/libexec/oah/libRosettaRuntime")
        #else
        return true
        #endif
    }

    func run(arguments: [String], arch: HelperArch = .intel, tool: HelperTool = .twain,
             onEvent: @escaping (ScanEvent) -> Void) {
        precondition(Thread.isMainThread)
        if let previous = process, previous.isRunning {
            // Un scan en cours ne se relance pas. Mais si le lancement précédent a déjà
            // rendu son résultat et que son processus finit seulement de se fermer,
            // on enchaîne dès qu'il a terminé au lieu d'ignorer la demande.
            guard finished else { return }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                previous.waitUntilExit()
                DispatchQueue.main.async {
                    self?.run(arguments: arguments, arch: arch, tool: tool, onEvent: onEvent)
                }
            }
            return
        }
        self.tool = tool
        let helper = Self.helperURL(tool)

        buffer.removeAll()
        finished = false
        runID += 1
        let id = runID

        let deliver: (ScanEvent) -> Void = { [weak self] event in
            DispatchQueue.main.async {
                // Un message tardif d'un lancement précédent ne doit pas clore celui-ci.
                guard let self, self.runID == id, !self.finished else { return }
                switch event {
                case .opening:
                    break // la surveillance reste armée tant que le pilote n'a pas répondu
                case .done, .failure, .status, .sources: // « status » et « sources » closent une simple interrogation
                    self.finished = true
                    self.cancelWatchdog()
                default:
                    self.cancelWatchdog()
                }
                onEvent(event)
            }
        }

        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            deliver(.failure(code: "missing_helper",
                             message: L("Le moteur de scan est absent de l'application. Relancez « ./build.sh ».")))
            return
        }

        if arch == .intel && !Self.canRunIntel {
            deliver(.failure(code: "rosetta", message: Self.rosettaMessage))
            return
        }

        let proc = Process()
        #if arch(arm64)
        // /usr/bin/arch choisit la tranche du binaire universel puis laisse sa place
        // au moteur (même PID) : les signaux d'arrêt lui parviennent donc directement.
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/arch")
        proc.arguments = [arch == .intel ? "-x86_64" : "-arm64", helper.path] + arguments
        #else
        proc.executableURL = helper
        proc.arguments = arguments
        #endif
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.parseQueue.async { self?.consume(data, deliver: deliver) }
        }

        proc.terminationHandler = { [weak self] finishedProc in
            // Petit délai : laisser le temps de lire les dernières lignes de sortie.
            self?.parseQueue.asyncAfter(deadline: .now() + 0.4) {
                let status = finishedProc.terminationStatus
                let crashed = finishedProc.terminationReason == .uncaughtSignal
                let message = crashed
                    ? L("Le pilote du scanner s'est arrêté de façon inattendue (signal %d). Débranchez puis rebranchez le scanner et réessayez.", Int(status))
                    : L("Le moteur de scan s'est arrêté sans réponse (code %d).", Int(status))
                deliver(.failure(code: "exit", message: message))
                DispatchQueue.main.async {
                    if self?.process === finishedProc { self?.process = nil }
                }
            }
        }

        do {
            try proc.run()
            process = proc
            armWatchdog(deliver: deliver)
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            let nsError = error as NSError
            let badCPU = nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EBADARCH)
            let message = badCPU
                ? Self.rosettaMessage
                : L("Impossible de lancer le moteur de scan : %@", error.localizedDescription)
            deliver(.failure(code: "launch", message: message))
        }
    }

    /// Demande l'arrêt de la session. Les pages déjà reçues sont conservées.
    func stop() {
        guard let proc = process, proc.isRunning else { return }
        proc.terminate()
        let pid = proc.processIdentifier
        // Le moteur natif termine la feuille engagée (une quinzaine de secondes au
        // plus) : le couper avant laisserait la feuille coincée dans le scanner.
        let grace: TimeInterval = tool == .native ? 45 : 4
        DispatchQueue.main.asyncAfter(deadline: .now() + grace) { [weak self] in
            if let current = self?.process, current === proc, current.isRunning {
                kill(pid, SIGKILL)
            }
        }
    }

    /// Arrêt immédiat (fermeture de l'application).
    func killNow() {
        guard let proc = process, proc.isRunning else { return }
        // Moteur natif : simple demande d'arrêt, pour qu'il arrête le moteur du
        // scanner et le libère proprement, même après la fermeture de l'app.
        kill(proc.processIdentifier, tool == .native ? SIGTERM : SIGKILL)
    }

    static var rosettaMessage: String {
        L("Rosetta n'est pas installé. Le pilote de ce scanner n'existe qu'en version Intel : installez Rosetta (Terminal : softwareupdate --install-rosetta) puis relancez.")
    }

    // MARK: - Interne

    private func armWatchdog(deliver: @escaping (ScanEvent) -> Void) {
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.finished, let proc = self.process, proc.isRunning else { return }
            deliver(.failure(code: "hang",
                             message: L("Le scanner ne répond pas. Vérifiez qu'aucune autre application de scan n'est ouverte, puis débranchez et rebranchez le scanner.")))
            kill(proc.processIdentifier, SIGKILL)
        }
        watchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + openTimeout, execute: item)
    }

    private func cancelWatchdog() {
        watchdog?.cancel()
        watchdog = nil
    }

    private func consume(_ data: Data, deliver: (ScanEvent) -> Void) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let line = String(data: lineData, encoding: .utf8),
                  line.hasPrefix("@@SCAN "),
                  let json = line.dropFirst(7).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
                  let event = Self.decode(object)
            else { continue }
            deliver(event)
        }
    }

    private static func decode(_ o: [String: Any]) -> ScanEvent? {
        switch o["event"] as? String {
        case "sources":
            let items = o["sources"] as? [[String: Any]] ?? []
            return .sources(names: items.compactMap { $0["name"] as? String })
        case "opening":
            return .opening
        case "waiting_paper":
            return .waitingPaper
        case "scanning":
            return .scanning
        case "status":
            return .status(name: o["name"] as? String ?? "Scanner",
                           paperLoaded: o["paperLoaded"] as? Bool,
                           duplex: o["duplex"] as? Bool ?? false)
        case "page":
            guard let path = o["path"] as? String else { return nil }
            return .page(url: URL(fileURLWithPath: path),
                         width: o["width"] as? Int ?? 0,
                         height: o["height"] as? Int ?? 0,
                         dpi: o["dpi"] as? Double ?? 200,
                         bitsPerPixel: o["bitsPerPixel"] as? Int ?? 24)
        case "done":
            return .done(pages: o["pages"] as? Int ?? 0, stopped: o["stopped"] as? Bool ?? false)
        case "error":
            let code = o["code"] as? String ?? "unknown"
            return .failure(code: code,
                            message: localizedMessage(code: code,
                                                      conditionCode: o["cc"] as? Int ?? 0,
                                                      fallback: o["message"] as? String))
        default:
            return nil // traces de débogage, etc.
        }
    }

    /// Message d'erreur dans la langue de l'utilisateur, d'après le code renvoyé par
    /// le moteur (qui, lui, ne parle que français).
    private static func localizedMessage(code: String, conditionCode: Int, fallback: String?) -> String {
        switch code {
        case "busy":
            return L("DSmobileCapture est ouvert et occupe le scanner. Quittez-le (Cmd+Q) puis réessayez.")
        case "dsm":
            return L("Impossible d'initialiser TWAIN sur ce Mac.")
        case "no_driver":
            return L("Aucun pilote de scanner TWAIN n'est installé. Installez le pilote du fabricant (pour un Brother DSmobile : il est livré avec DSmobileCapture).")
        case "no_source":
            return L("Le pilote de ce scanner n'est plus installé.")
        case "open", "offline":
            return L("Scanner introuvable. Vérifiez qu'il est branché et allumé.")
        case "no_paper":
            return L("Aucune feuille détectée. Insérez une page dans le scanner puis relancez.")
        case "setting":
            return L("Le scanner a refusé un réglage.")
        case "cancelled":
            return L("Scan annulé.")
        case "closed":
            return L("Le pilote du scanner a interrompu le scan.")
        case "timeout":
            return L("Le scanner n'a rien envoyé. Vérifiez que la feuille est bien engagée.")
        case "format":
            return L("Le scanner a renvoyé un format d'image inattendu.")
        case "empty":
            return L("Le scanner a renvoyé une image vide.")
        case "write":
            return L("Impossible d'écrire l'image temporaire sur le disque.")
        case "in_use":
            return L("Le scanner est déjà utilisé par une autre application.")
        case "needs_prepare":
            return L("Autorisation administrateur nécessaire : sans le pilote Brother, macOS doit d'abord libérer le scanner. À refaire après chaque branchement.")
        case "denied":
            return L("macOS refuse l'accès au scanner. Vérifiez les autorisations de l'app dans Réglages Système > Confidentialité et sécurité.")
        case "locked":
            return L("Le scanner est resté verrouillé par une opération précédente. Débranchez-le puis rebranchez-le.")
        case "calibration":
            return L("Le scanner demande un étalonnage, que le moteur natif ne sait pas encore faire.")
        case "identity":
            return L("Ce scanner n'est pas reconnu par le moteur natif.")
        case "device":
            return L("Le scanner a signalé une erreur. Vérifiez qu'aucune feuille n'est coincée, puis réessayez.")
        case "usb":
            return L("La liaison USB avec le scanner a été interrompue. Débranchez puis rebranchez le scanner.")
        case "enable", "imageinfo", "transfer":
            // Codes de condition TWAIN (TWCC_*).
            switch conditionCode {
            case 20: return L("Bourrage papier. Ouvrez le scanner, retirez la feuille et réessayez.")
            case 21: return L("Plusieurs feuilles ont été entraînées en même temps.")
            case 23: return L("Le scanner ne répond plus. Vérifiez le câble USB.")
            case 2: return L("Mémoire insuffisante pour ce scan. Essayez une résolution plus basse.")
            case 4: return L("Le scanner est déjà utilisé par une autre application.")
            default: return L("Erreur du pilote du scanner (code %d).", conditionCode)
            }
        default:
            return fallback ?? L("Erreur inconnue du scanner.")
        }
    }
}
