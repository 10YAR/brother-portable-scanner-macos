import Foundation

// Traduction de l'interface.
//
// La clé d'un texte est son libellé français. Les traductions se trouvent dans
// Resources/<langue>.lproj/Localizable.strings ; l'app suit la langue de macOS.
// Pour ajouter une langue : copier Resources/en.lproj en <code>.lproj, traduire
// la partie droite de chaque ligne, puis relancer ./build.sh.

/// Texte traduit dans la langue courante.
func L(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

/// Texte traduit avec paramètres (%@ pour un texte, %d pour un nombre).
func L(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: NSLocalizedString(key, comment: ""), locale: Locale.current, arguments: arguments)
}

/// Choisit la forme singulier ou pluriel. `many` contient un %d.
func LPlural(_ count: Int, one: String, many: String) -> String {
    count == 1 ? L(one) : L(many, count)
}

// MARK: - Choix de la langue par l'utilisateur

/// Langue de l'interface. `nil` = suivre la langue de macOS.
///
/// Le choix est enregistré dans les préférences de l'app (clé standard « AppleLanguages »,
/// la même que Réglages Système > Langue et région > Applications). Il s'applique au
/// lancement : l'app doit donc redémarrer après un changement.
enum AppLanguage {
    static let automatic = "auto"

    /// Codes des langues livrées avec l'app (dossiers .lproj), triés par nom.
    static var available: [String] {
        // Set : macOS peut renvoyer chaque langue deux fois (dossier .lproj + Info.plist).
        Set(Bundle.main.localizations)
            .filter { $0 != "Base" }
            .sorted { name(for: $0).localizedCaseInsensitiveCompare(name(for: $1)) == .orderedAscending }
    }

    /// Nom de la langue dans cette langue (« Deutsch », « Español »…).
    static func name(for code: String) -> String {
        let locale = Locale(identifier: code)
        let name = locale.localizedString(forLanguageCode: code) ?? code
        return name.prefix(1).uppercased(with: locale) + name.dropFirst()
    }

    /// Choix enregistré pour cette app, ou `automatic`.
    static var current: String {
        guard let id = Bundle.main.bundleIdentifier,
              let domain = UserDefaults.standard.persistentDomain(forName: id),
              let languages = domain["AppleLanguages"] as? [String],
              let first = languages.first
        else { return automatic }
        let code = Locale(identifier: first).language.languageCode?.identifier ?? first
        return available.contains(code) ? code : automatic
    }

    static func save(_ code: String) {
        if code == automatic {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([code], forKey: "AppleLanguages")
        }
        UserDefaults.standard.synchronize()
    }
}
