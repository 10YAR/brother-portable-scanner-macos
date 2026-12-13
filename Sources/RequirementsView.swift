import SwiftUI
import AppKit

/// Fenêtre affichée au lancement quand il manque quelque chose pour scanner.
struct RequirementsView: View {
    @EnvironmentObject private var model: ScanModel

    var body: some View {
        let status = model.requirements

        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: status.allMet ? "checkmark.seal.fill" : "wrench.and.screwdriver.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(status.allMet ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Prérequis").font(.title2).bold()
                    Text(status.allMet ? L("Tout est prêt.") : L("Il manque un composant pour pouvoir scanner."))
                        .foregroundStyle(.secondary)
                }
            }

            // --- Pilote du scanner
            requirementBox(
                title: L("Pilote du scanner"),
                met: status.driverInstalled,
                detail: status.driverInstalled ? status.drivers.joined(separator: ", ") : nil
            ) {
                if !status.driverInstalled {
                    if let device = status.connectedDevice {
                        Text(L("Scanner détecté : %@", device))
                            .font(.callout).bold()
                    }
                    Text("Installez le logiciel Brother de votre scanner (il contient le pilote), puis cliquez sur Vérifier à nouveau. L'application DSmobileCapture peut ensuite être supprimée : seul le pilote est utilisé.")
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

            // --- Rosetta (seulement si ce Mac en a besoin)
            if status.needsRosetta {
                requirementBox(title: "Rosetta", met: status.rosettaInstalled, detail: nil) {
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

    private func requirementBox<Content: View>(title: String, met: Bool, detail: String?,
                                               @ViewBuilder content: () -> Content) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: met ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(met ? .green : .red)
                    Text(verbatim: title).font(.headline)
                    Spacer()
                    Text(met ? L("Installé") : L("Non installé"))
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
