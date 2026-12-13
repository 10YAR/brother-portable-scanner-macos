import Foundation
import IOKit
import IOKit.kext

/// Ce qu'il faut sur le Mac, en plus de l'app, pour pouvoir scanner.
struct RequirementsStatus: Equatable {
    /// Pilotes TWAIN installés (noms des paquets .ds, sans extension).
    var drivers: [String]
    /// Vrai si le Mac a besoin de Rosetta pour charger le pilote (Apple Silicon + pilote Intel).
    var needsRosetta: Bool
    var rosettaInstalled: Bool
    /// Nom USB d'un appareil Brother branché, s'il y en a un (ex. « DS-720D »).
    var connectedDevice: String?
    /// Vrai pour les scanners Brother DSmobile : leur pilote passe par une extension
    /// noyau de Brother (BrKernel), installée par le même installeur que le pilote.
    var needsKernelExtension: Bool
    var kernelExtension: KernelExtensionState

    enum KernelExtensionState: Equatable {
        case loaded      // installée et active
        case notLoaded   // présente sur le disque, mais macOS ne l'a pas chargée
        case missing
    }

    var driverInstalled: Bool { !drivers.isEmpty }
    var rosettaOK: Bool { !needsRosetta || rosettaInstalled }
    var kernelExtensionOK: Bool { !needsKernelExtension || kernelExtension == .loaded }
    var allMet: Bool { driverInstalled && rosettaOK && kernelExtensionOK }
}

enum Requirements {
    private static let driverFolders = [
        "/Library/Image Capture/TWAIN Data Sources",
        NSHomeDirectory() + "/Library/Image Capture/TWAIN Data Sources",
    ]

    /// Scanners pris en charge par l'extension noyau BrKernel de Brother.
    private static let dsMobileModels = ["DS-620", "DS-720D", "DS-820W", "DS-920DW", "MDS-820W"]
    private static let kernelExtensionID = "com.BrKernel"
    private static let kernelExtensionPath = "/Library/Extensions/BrKernel.kext"

    static func check() -> RequirementsStatus {
        let bundles = installedDriverBundles()
        let drivers = bundles.map { $0.deletingPathExtension().lastPathComponent }
        let device = connectedBrotherDevice()
        let isDSMobile = (drivers + [device].compactMap { $0 }).contains { name in
            dsMobileModels.contains { name.uppercased().contains($0) }
        }
        var status = RequirementsStatus(
            drivers: drivers,
            needsRosetta: false,
            rosettaInstalled: ScanEngine.canRunIntel,
            connectedDevice: device,
            needsKernelExtension: isDSMobile,
            kernelExtension: kernelExtensionState()
        )
        #if arch(arm64)
        // Rosetta est inutile seulement si tous les pilotes installés existent en natif.
        // Sans aucun pilote on l'annonce quand même : ceux des Brother DSmobile sont Intel.
        let allNative = !bundles.isEmpty && bundles.allSatisfy { url in
            Bundle(url: url)?.executableArchitectures?.contains(NSNumber(value: NSBundleExecutableArchitectureARM64)) ?? false
        }
        status.needsRosetta = !allNative
        #endif

        // Aide au développement : simuler un prérequis manquant pour voir la fenêtre.
        //   open "…app" --args -debugMissingRequirements driver,rosetta
        if let simulate = UserDefaults.standard.string(forKey: "debugMissingRequirements") {
            if simulate.contains("driver") { status.drivers = [] }
            if simulate.contains("rosetta") { status.needsRosetta = true; status.rosettaInstalled = false }
            if simulate.contains("kextoff") {
                status.needsKernelExtension = true; status.kernelExtension = .notLoaded
            } else if simulate.contains("kext") {
                status.needsKernelExtension = true; status.kernelExtension = .missing
            }
        }
        return status
    }

    /// État de l'extension noyau Brother. Lecture seule : l'app ne l'installe pas et
    /// ne peut pas l'installer (macOS exige un administrateur et une autorisation).
    private static func kernelExtensionState() -> RequirementsStatus.KernelExtensionState {
        let loaded = KextManagerCopyLoadedKextInfo([kernelExtensionID] as CFArray, nil)?
            .takeRetainedValue() as? [String: Any]
        if loaded?[kernelExtensionID] != nil { return .loaded }
        return FileManager.default.fileExists(atPath: kernelExtensionPath) ? .notLoaded : .missing
    }

    private static func installedDriverBundles() -> [URL] {
        var found: [URL] = []
        for folder in driverFolders {
            let url = URL(fileURLWithPath: folder)
            let items = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
            found.append(contentsOf: items.filter { $0.pathExtension.lowercased() == "ds" })
        }
        return found.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Cherche un appareil USB du fabricant Brother (identifiant 0x04F9).
    private static func connectedBrotherDevice() -> String? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var name: String?
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            let vendor = IORegistryEntryCreateCFProperty(service, "idVendor" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber
            guard vendor?.intValue == 0x04F9 else { continue }
            if let product = IORegistryEntryCreateCFProperty(service, "USB Product Name" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String {
                name = product.trimmingCharacters(in: .whitespaces)
            }
        }
        return name
    }

    /// Page officielle Brother où télécharger le logiciel (donc le pilote) du scanner.
    /// Le pilote appartient à Brother : il ne peut pas être fourni avec cette app.
    static func downloadPage(for device: String?) -> URL {
        if let device, device.uppercased().contains("DS-720D") {
            return URL(string: "https://support.brother.com/g/b/downloadtop.aspx?c=us&lang=en&prod=ds720d_all")!
        }
        return URL(string: "https://support.brother.com/g/b/productsearch.aspx?c=us&lang=en&content=dl")!
    }

    /// Installe Rosetta avec l'outil d'Apple. `completion` reçoit vrai en cas de succès.
    static func installRosetta(completion: @escaping (Bool) -> Void) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/softwareupdate")
        process.arguments = ["--install-rosetta", "--agree-to-license"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { finished in
            DispatchQueue.main.async {
                completion(finished.terminationStatus == 0 && ScanEngine.canRunIntel)
            }
        }
        do {
            try process.run()
        } catch {
            completion(false)
        }
    }
}
