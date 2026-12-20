/// The package identifier is used as an argument when launching an app.
public enum AndroidPackage {
  public static func isValidName(_ value: String) -> Bool {
    value.wholeMatch(of: #/[a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z][a-zA-Z0-9_]*)*/#) != nil
  }
}
