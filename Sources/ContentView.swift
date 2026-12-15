import SwiftUI
import AppKit

struct ContentView: View {
    @EnvironmentObject private var model: ScanModel

    @AppStorage("scan.mode") private var mode = "color"
    @AppStorage("scan.dpi") private var dpi = 200
    @AppStorage("scan.duplex") private var duplex = false
    @AppStorage("save.format") private var formatRaw = ExportFormat.pdf.rawValue
    @AppStorage("save.folder") private var folderPath = ""

    @State private var baseName = ContentView.defaultName()
    @State private var confirmClear = false
    @State private var confirmServiceInstall = false
    @State private var language = AppLanguage.current
    @State private var pendingLanguage: String?

    private var format: ExportFormat { ExportFormat(rawValue: formatRaw) ?? .pdf }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 270)
            Divider()
            PreviewPane()
                .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            PageList()
                .frame(width: 180)
        }
        .frame(minWidth: 980, minHeight: 660)
        .onAppear { model.refreshScannerStatus(showRequirementsIfMissing: true) }
        .sheet(isPresented: $model.showRequirements) {
            RequirementsView()
                .environmentObject(model)
        }
        .alert("Une erreur est survenue", isPresented: Binding(
            get: { model.alertMessage != nil },
            set: { if !$0 { model.alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
        .confirmationDialog("Changer de langue ?", isPresented: Binding(
            get: { pendingLanguage != nil },
            set: { if !$0 { cancelLanguageChange() } }
        )) {
            Button("Redémarrer") {
                if let code = pendingLanguage {
                    AppLanguage.save(code)
                    AppDelegate.relaunch()
                }
            }
            Button("Annuler", role: .cancel) { cancelLanguageChange() }
        } message: {
            Text(model.hasUnsavedPages
                 ? L("L'app va redémarrer pour appliquer la langue. Les pages non enregistrées seront perdues.")
                 : L("L'app va redémarrer pour appliquer la langue."))
        }
        .alert("Installer le service d'autorisation ?", isPresented: $confirmServiceInstall) {
            Button("Installer") { model.installAuthorizationService() }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("macOS demandera votre mot de passe une seule fois. Un petit service système sera installé dans /Library : il ne sait faire qu'une chose, libérer le scanner DS-720D du pilote de stockage de macOS, et seulement quand cette app le demande. Tout programme de ce Mac pourra aussi le lui demander. Vous pouvez le désinstaller ici à tout moment.")
        }
        .confirmationDialog("Effacer toutes les pages ?", isPresented: $confirmClear) {
            Button("Effacer les pages", role: .destructive) {
                model.clearPages()
                baseName = ContentView.defaultName()
            }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("Les pages scannées n'ont pas été enregistrées. Elles seront perdues.")
        }
    }

    // MARK: - Colonne de gauche

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                scannerSection
                Divider()
                saveSection
                Divider()
                languageSection
            }
            .padding(16)
        }
    }

    private var scannerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Numérisation").font(.headline)

            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(scannerColor)
                    .frame(width: 9, height: 9)
                    .padding(.top, 4)
                Text(model.scannerText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button {
                    model.refreshScannerStatus()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Vérifier à nouveau le scanner")
                .disabled(model.isBusy || model.scannerState == .checking)
            }

            if model.scannerState == .needsAuthorization {
                Button {
                    model.authorizeNativeScanner()
                } label: {
                    Label(model.authorizing ? L("Autorisation en cours…") : L("Autoriser…"), systemImage: "lock.open")
                }
                .disabled(model.isBusy || model.authorizing)
            }

            if model.selectedSource?.isNative == true {
                nativeServiceRow
            }

            if !model.requirements.allMet {
                Button {
                    model.showRequirements = true
                } label: {
                    Label("Prérequis…", systemImage: "wrench.and.screwdriver")
                }
                .disabled(model.isBusy)
            }

            if model.sources.count > 1 {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Appareil").font(.subheadline)
                    Picker("Appareil", selection: Binding(
                        get: { model.selectedSourceName },
                        set: { model.selectSource($0) }
                    )) {
                        ForEach(model.sources) { source in
                            Text(verbatim: source.displayName).tag(source.name)
                        }
                    }
                    .labelsHidden()
                    .disabled(model.isBusy || model.scannerState == .checking)
                }
            }

            Group {
            VStack(alignment: .leading, spacing: 4) {
                Text("Mode").font(.subheadline)
                Picker("Mode", selection: $mode) {
                    Text("Couleur").tag("color")
                    Text("Gris").tag("gray")
                    Text("N&B").tag("bw")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Résolution").font(.subheadline)
                Picker("Résolution", selection: $dpi) {
                    Text("150 dpi").tag(150)
                    Text("200 dpi").tag(200)
                    Text("300 dpi").tag(300)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            Toggle("Recto-verso", isOn: $duplex)
                .disabled(!model.duplexAvailable)
                .help(model.duplexAvailable
                      ? L("Numérise les deux faces de chaque feuille en un seul passage.")
                      : L("Ce scanner ne gère pas le recto-verso."))
            }
            .disabled(model.isBusy) // réglages figés pendant une session

            if model.isBusy {
                Button(role: .destructive) {
                    model.stopScan()
                } label: {
                    Label(model.phase == .waitingNext ? L("Terminer") : L("Annuler"), systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .disabled(model.phase == .stopping)
                .keyboardShortcut(.escape, modifiers: [])
            } else {
                Button {
                    model.startScan(mode: mode, dpi: dpi, duplex: duplex)
                } label: {
                    Label(model.pages.isEmpty ? L("Scanner") : L("Scanner d'autres pages"), systemImage: "scanner")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .disabled(!model.canStart)
                .keyboardShortcut("r", modifiers: .command)
            }

            HStack(alignment: .top, spacing: 8) {
                if model.isBusy {
                    ProgressView().controlSize(.small)
                }
                Text(model.statusText)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Service d'autorisation du moteur natif : proposer de l'installer, ou de le retirer.
    @ViewBuilder private var nativeServiceRow: some View {
        switch model.serviceState {
        case .notInstalled:
            Button("Ne plus demander…") { confirmServiceInstall = true }
                .buttonStyle(.link)
                .font(.callout)
                .disabled(model.isBusy || model.authorizing)
                .help("Installer le service d'autorisation : mot de passe demandé une seule fois")
        case .installed, .outdated:
            VStack(alignment: .leading, spacing: 4) {
                Text(model.serviceState == .outdated
                     ? L("Service d'autorisation installé (ancienne version).")
                     : L("Service d'autorisation installé : plus de mot de passe à chaque branchement."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    if model.serviceState == .outdated {
                        Button("Mettre à jour…") { model.installAuthorizationService() }
                    }
                    Button("Désinstaller…") { model.uninstallAuthorizationService() }
                }
                .buttonStyle(.link)
                .font(.callout)
                .disabled(model.isBusy || model.authorizing)
            }
        }
    }

    private var scannerColor: Color {
        switch model.scannerState {
        case .ready: return .green
        case .unavailable: return .red
        case .needsAuthorization: return .orange
        case .checking, .unknown: return .gray
        }
    }

    private var saveSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Enregistrement").font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("Format").font(.subheadline)
                Picker("Format", selection: $formatRaw) {
                    ForEach(ExportFormat.allCases) { f in
                        Text(f.label).tag(f.rawValue)
                    }
                }
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Nom du fichier").font(.subheadline)
                TextField("Nom du fichier", text: $baseName)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Dossier").font(.subheadline)
                HStack {
                    Image(systemName: "folder")
                        .foregroundStyle(.secondary)
                    Text(folderLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(folderPath.isEmpty ? .secondary : .primary)
                        .help(folderPath)
                    Spacer(minLength: 0)
                    Button("Choisir…") { chooseFolder() }
                }
            }

            Button {
                save()
            } label: {
                Label("Enregistrer", systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .disabled(model.pages.isEmpty || model.isBusy)
            .keyboardShortcut("s", modifiers: .command)

            if !model.savedURLs.isEmpty {
                Button("Afficher dans le Finder") { model.revealSaved() }
                    .buttonStyle(.link)
            }

            Button("Nouveau document") {
                if model.hasUnsavedPages {
                    confirmClear = true
                } else {
                    model.clearPages()
                    baseName = ContentView.defaultName()
                }
            }
            .disabled(model.pages.isEmpty || model.isBusy)
        }
    }

    private var languageSection: some View {
        HStack {
            Image(systemName: "globe")
                .foregroundStyle(.secondary)
            Picker("Langue", selection: Binding(
                get: { language },
                set: { newValue in
                    guard newValue != language else { return }
                    language = newValue
                    pendingLanguage = newValue
                }
            )) {
                Text("Automatique (langue du Mac)").tag(AppLanguage.automatic)
                Divider()
                ForEach(AppLanguage.available, id: \.self) { code in
                    Text(verbatim: AppLanguage.name(for: code)).tag(code)
                }
            }
            .labelsHidden()
            .help(L("Langue"))
        }
        .disabled(model.isBusy)
    }

    private func cancelLanguageChange() {
        pendingLanguage = nil
        language = AppLanguage.current
    }

    private var folderLabel: String {
        folderPath.isEmpty ? L("Aucun dossier choisi") : FileManager.default.displayName(atPath: folderPath)
    }

    // MARK: - Actions

    @discardableResult
    private func chooseFolder() -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L("Choisir")
        panel.message = L("Choisissez le dossier où enregistrer les scans.")
        if !folderPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: folderPath)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        folderPath = url.path
        return true
    }

    private func save() {
        if folderPath.isEmpty || !FileManager.default.fileExists(atPath: folderPath) {
            guard chooseFolder() else { return }
        }
        model.save(format: format, folder: URL(fileURLWithPath: folderPath), baseName: baseName)
    }

    static func defaultName() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = L("yyyy-MM-dd HH'h'mm") // format d'heure propre à chaque langue
        return "Scan " + formatter.string(from: Date())
    }
}

// MARK: - Aperçu

struct PreviewPane: View {
    @EnvironmentObject private var model: ScanModel

    var body: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)
            if let page = model.selectedPage {
                VStack(spacing: 10) {
                    PageImage(page: page)
                        .padding(.horizontal, 24)
                        .padding(.top, 24)
                    Text(info(for: page))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: 12) {
                        Button {
                            model.rotate(page.id, clockwise: false)
                        } label: {
                            Label("Pivoter à gauche", systemImage: "rotate.left")
                        }
                        Button {
                            model.rotate(page.id, clockwise: true)
                        } label: {
                            Label("Pivoter à droite", systemImage: "rotate.right")
                        }
                        Button(role: .destructive) {
                            model.delete(page.id)
                        } label: {
                            Label("Supprimer la page", systemImage: "trash")
                        }
                    }
                    .fixedSize()
                    .disabled(model.isBusy)
                    .padding(.bottom, 14)
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "doc.viewfinder")
                        .font(.system(size: 46))
                        .foregroundStyle(.tertiary)
                    Text("Aucune page")
                        .font(.title3)
                    Text("Insérez une feuille dans le scanner,\npuis cliquez sur Scanner.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func info(for page: ScannedPage) -> String {
        let index = (model.pages.firstIndex { $0.id == page.id } ?? 0) + 1
        return L("Page %d sur %d · %d × %d px · %d dpi", index, model.pages.count, page.width, page.height, Int(page.dpi.rounded()))
    }
}

/// Affiche une page à l'échelle de la zone disponible, chargée hors du thread principal.
struct PageImage: View {
    let page: ScannedPage
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .background(Color.white)
                    .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(page.id)-\(page.revision)") {
            let url = page.url
            let loaded = await Task.detached(priority: .userInitiated) {
                Exporter.thumbnail(for: url, maxPixel: 2200)
            }.value
            if !Task.isCancelled { image = loaded }
        }
    }
}

// MARK: - Liste des pages

struct PageList: View {
    @EnvironmentObject private var model: ScanModel

    var body: some View {
        VStack(spacing: 0) {
            Text(model.pages.isEmpty ? L("Pages") : L("Pages (%d)", model.pages.count))
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            Divider()
            List(selection: $model.selectedID) {
                ForEach(Array(model.pages.enumerated()), id: \.element.id) { index, page in
                    VStack(spacing: 4) {
                        Group {
                            if let thumb = page.thumbnail {
                                Image(nsImage: thumb)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                            } else {
                                Rectangle().fill(.quaternary)
                            }
                        }
                        .frame(height: 150)
                        .background(Color.white)
                        .border(Color.secondary.opacity(0.4))
                        Text(L("Page %d", index + 1))
                            .font(.caption)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .tag(page.id)
                    .contextMenu {
                        Button("Pivoter à gauche") { model.rotate(page.id, clockwise: false) }
                        Button("Pivoter à droite") { model.rotate(page.id, clockwise: true) }
                        Divider()
                        Button("Supprimer la page", role: .destructive) { model.delete(page.id) }
                    }
                }
                .onMove { source, destination in
                    model.move(from: source, to: destination)
                }
            }
            .listStyle(.plain)
            .disabled(model.phase == .stopping)
            if model.pages.count > 1 {
                Divider()
                Text("Glissez une page pour changer l'ordre.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
        }
    }
}
