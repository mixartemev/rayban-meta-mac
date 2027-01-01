import Foundation

/// The language macOS picked for this app.
let uiLocale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")

/// Text for the person. The English text is the key; the translations lie in `glasses-videos-strings/<language>.lproj`.
func L(_ english: String, _ values: CVarArg...) -> String {
    let text = Bundle.main.localizedString(forKey: english, value: english, table: nil)
    return values.isEmpty ? text : String(format: text, locale: uiLocale, arguments: values)
}
