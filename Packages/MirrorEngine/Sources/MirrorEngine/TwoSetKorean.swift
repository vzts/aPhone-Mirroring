/// The unfinished syllable is the only state retained. Ending composition
/// before a selection or input-source change must not replay a prior syllable.
public struct TwoSetKorean {
  private static let leads = Array("ㄱㄲㄴㄷㄸㄹㅁㅂㅃㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ")
  private static let vowels = Array("ㅏㅐㅑㅒㅓㅔㅕㅖㅗㅘㅙㅚㅛㅜㅝㅞㅟㅠㅡㅢㅣ")
  private static let tails = Array(" ㄱㄲㄳㄴㄵㄶㄷㄹㄺㄻㄼㄽㄾㄿㅀㅁㅂㅄㅅㅆㅇㅈㅊㅋㅌㅍㅎ")
  private static let pairs: [String: Character] = [
    "ㅗㅏ":"ㅘ", "ㅗㅐ":"ㅙ", "ㅗㅣ":"ㅚ", "ㅜㅓ":"ㅝ", "ㅜㅔ":"ㅞ", "ㅜㅣ":"ㅟ", "ㅡㅣ":"ㅢ",
    "ㄱㅅ":"ㄳ", "ㄴㅈ":"ㄵ", "ㄴㅎ":"ㄶ", "ㄹㄱ":"ㄺ", "ㄹㅁ":"ㄻ", "ㄹㅂ":"ㄼ",
    "ㄹㅅ":"ㄽ", "ㄹㅌ":"ㄾ", "ㄹㅍ":"ㄿ", "ㄹㅎ":"ㅀ", "ㅂㅅ":"ㅄ"
  ]
  // macOS ANSI virtual key codes for the standard two-set layout.
  private static let keys: [UInt16: Character] = [
    12:"ㅂ", 13:"ㅈ", 14:"ㄷ", 15:"ㄱ", 17:"ㅅ", 16:"ㅛ", 32:"ㅕ", 34:"ㅑ", 31:"ㅐ", 35:"ㅔ",
    0:"ㅁ", 1:"ㄴ", 2:"ㅇ", 3:"ㄹ", 5:"ㅎ", 4:"ㅗ", 38:"ㅓ", 40:"ㅏ", 37:"ㅣ",
    6:"ㅋ", 7:"ㅌ", 8:"ㅊ", 9:"ㅍ", 11:"ㅠ", 45:"ㅜ", 46:"ㅡ"
  ]
  private static let shifted: [UInt16: Character] =
    [12:"ㅃ", 13:"ㅉ", 14:"ㄸ", 15:"ㄲ", 17:"ㅆ", 31:"ㅒ", 35:"ㅖ"]
  private var strokes: [Character] = []
  public init() {}
  public var isEmpty: Bool { strokes.isEmpty }
  public var marked: String { Self.compose(strokes) ?? "" }
  public mutating func reset() { strokes.removeAll() }
  public mutating func backspace() { _ = strokes.popLast() }

  /// nil means a non-letter. An empty commit updates only the active mark.
  public mutating func type(key: UInt16, shift: Bool) -> String? {
    guard let jamo = (shift ? Self.shifted[key] : nil) ?? Self.keys[key] else { return nil }
    if Self.compose(strokes + [jamo]) != nil {
      strokes.append(jamo)
      return ""
    }
    // A vowel moves the last consonant of a final cluster to the new syllable.
    if Self.vowels.contains(jamo), let last = strokes.last, Self.leads.contains(last), strokes.count > 1 {
      strokes.removeLast()
      let previous = marked
      strokes = [last, jamo]
      return previous
    }
    let previous = marked
    strokes = [jamo]
    return previous
  }

  private static func compose(_ keys: [Character]) -> String? {
    guard let first = keys.first else { return nil }
    if keys.count == 1 { return String(first) }
    guard let lead = leads.firstIndex(of: first) else {
      guard let pair = pairs[String(keys)], vowels.contains(pair) else { return nil }
      return String(pair)
    }
    guard var vowel = vowels.firstIndex(of: keys[1]) else { return nil }
    var rest = keys.dropFirst(2)
    if let next = rest.first, let pair = pairs[String([keys[1], next])], let index = vowels.firstIndex(of: pair) {
      vowel = index
      rest = rest.dropFirst()
    }
    var tail = 0
    if let next = rest.first {
      guard let consonant = rest.count == 1 ? next : pairs[String(rest)],
            let index = tails.firstIndex(of: consonant) else { return nil }
      tail = index
    }
    return UnicodeScalar(0xAC00 + (lead * 21 + vowel) * 28 + tail).map(String.init)
  }
}
