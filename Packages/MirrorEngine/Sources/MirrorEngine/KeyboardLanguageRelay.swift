import ScrcpyClient

/// Forward language changes, not a guessed phone language. A phone keyboard
/// may have its own language order and may not expose its current subtype.
public struct KeyboardLanguageRelay {
  private var lastLanguage: String?

  public init(language: String?) {
    lastLanguage = Self.primary(language)
  }

  private static func primary(_ language: String?) -> String? {
    guard let tag = language?.split(whereSeparator: { $0 == "-" || $0 == "_" }).first?.lowercased(),
          tag != "und" else { return nil }
    return tag
  }

  // The input source notification and the first key can arrive in either order.
  public mutating func update(language: String?) -> [ControlMessage] {
    guard let next = Self.primary(language) else { return [] }
    defer { lastLanguage = next }
    guard let lastLanguage, lastLanguage != next else { return [] }
    return Self.switchKey
  }

  public static var switchKey: [ControlMessage] {
    [.keycode(204, action: .down), .keycode(204, action: .up)] // KEYCODE_LANGUAGE_SWITCH
  }
}
