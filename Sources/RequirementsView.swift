import SwiftUI
import AppKit

/// Fenêtre affichée au lancement quand il manque quelque chose pour scanner.
///
/// Deux voies possibles : le Brother DS-720D, que l'app pilote directement sans
/// rien installer (moteur natif), et les autres scanners, qui demandent le pilote
/// du fabricant.
struct RequirementsView: View {
    @EnvironmentObject private var model: ScanModel

    var body: some View {
        let status = model.requirements
        // Aucun scanner Brother branché : on ne sait pas encore quelle voie s'applique.
        let nothingConnected = status.connectedDevice == nil

        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: status.allMet ? "checkmark.seal.fill" : "wrench.and.screwdriver.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(status.allMet ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Prérequis").font(.title2).bold()
                    Text(status.allMet ? L("Tout est prêt.")
                         : nothingConnected && !status.driverInstalled ? L("Branchez votre scanner pour commencer.")
                         : L("Il manque un composant pour pouvoir scanner."))
                        .foregroundStyle(.secondary)
                }
            }

            // --- Brother DS-720D : rien à installer
            if nothingConnected && !status.driverRouteMet {
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: "cable.connector")
                                .foregroundStyle(.blue)
                            Text(verbatim: "Brother DS-720D").font(.headline)
                            Spacer()
                            Text("Rien à installer")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Text("Aucun logiciel Brother n'est nécessaire pour ce modèle : l'app le pilote directement (moteur natif, expérimental). Branchez le scanner, puis cliquez sur Vérifier à nouveau.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                }
                Text("Pour un autre scanner Brother, le pilote du fabricant est nécessaire :")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // --- Pilote du scanner
            requirementBox(
                title: L("Pilote du scanner"),
                met: status.driverInstalled,
                state: status.driverInstalled ? L("Installé") : L("Non installé"),
                detail: status.driverInstalled ? status.drivers.joined(separator: ", ") : nil
            ) {
                if !status.driverInstalled {
                    if let device = status.connectedDevice {
                        Text(L("Scanner détecté : %@", device))
                            .font(.callout).bold()
                    }
                    Text("Installez le logiciel Brother de votre scanner : il contient le pilote et une extension système, que macOS vous demandera d'autoriser. Cliquez ensuite sur Vérifier à nouveau. L'application DSmobileCapture elle-même peut être supprimée après l'installation.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        NSWorkspace.shared.open(Requirements.downloadPage(for: status.connectedDevice))
                    } label: {
                        Label("Ouvrir la page de téléchargement Brother", systemImage: "arrow.up.right.square")
                    }
                }
            }

            // --- Extension noyau Brother (scanners DSmobile)
            if status.needsKernelExtension {
                requirementBox(
                    title: L("Extension système Brother"),
                    met: status.kernelExtension == .loaded,
                    state: kernelExtensionLabel(status.kernelExtension),
                    detail: nil
                ) {
                    switch status.kernelExtension {
                    case .loaded:
                        EmptyView()
                    case .missing:
                        Text("Le pilote en a besoin pour dialoguer avec le scanner. Elle est installée par le logiciel Brother, en même temps que le pilote.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    case .notLoaded:
                        Text("Elle est installée mais macOS ne l'a pas activée. Ouvrez Réglages Système > Confidentialité et sécurité, autorisez le logiciel Brother, puis redémarrez le Mac.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            // --- Rosetta (seulement si ce Mac en a besoin)
            if status.needsRosetta {
                requirementBox(title: "Rosetta", met: status.rosettaInstalled,
                               state: status.rosettaInstalled ? L("Installé") : L("Non installé"), detail: nil) {
                    if !status.rosettaInstalled {
                        Text("Composant Apple qui permet au pilote du scanner, prévu pour les Mac Intel, de fonctionner sur ce Mac.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if model.installingRosetta {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Installation de Rosetta…").font(.callout)
                            }
                        } else {
                            Button {
                                model.installRosetta()
                            } label: {
                                Label("Installer Rosetta", systemImage: "arrow.down.circle")
                            }
                            Text("En cliquant, vous acceptez la licence d'utilisation d'Apple pour Rosetta.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if model.rosettaInstallFailed {
                            Text("L'installation de Rosetta a échoué. Ouvrez le Terminal et lancez : softwareupdate --install-rosetta")
                                .font(.callout)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            HStack {
                Button("Vérifier à nouveau") { model.recheckRequirements() }
                    .disabled(model.installingRosetta)
                Spacer()
                Button("Fermer") { model.showRequirements = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 500)
    }

    private func kernelExtensionLabel(_ state: RequirementsStatus.KernelExtensionState) -> String {
        switch state {
        case .loaded: return L("Installée")
        case .notLoaded: return L("Pas activée")
        case .missing: return L("Non installée")
        }
    }

    private func requirementBox<Content: View>(title: String, met: Bool, state: String, detail: String?,
                                               @ViewBuilder content: () -> Content) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: met ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(met ? .green : .red)
                    Text(verbatim: title).font(.headline)
                    Spacer()
                    Text(verbatim: state)
                        .font(.callout)
                        .foregroundStyle(met ? Color.secondary : Color.red)
                }
                if let detail {
                    Text(verbatim: detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }
}
