import Foundation

public enum DiagnosticRedactor {
  public static func sanitize(_ text: String) -> String {
    if text.range(
      of: "(?i)(cookie|authorization|sessdata|bili_jct|qrcode_key|access_key|access_token|refresh_token|id_token|csrf|api_key|bearer|\\bsk-|dedeuserid|buvid)", options: .regularExpression)
      != nil
    {
      return "[credential-bearing diagnostic redacted]"
    }
    return text.replacingOccurrences(
      of: "(?i)(?:https?|wss?|ss)://[^\\s\\\"<>]+", with: "[URL redacted]", options: .regularExpression)
  }
}
