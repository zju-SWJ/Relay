import Foundation

func uniqueFiles(_ urls: [URL]) -> [URL] {
  var seen = Set<String>()
  return urls.filter { $0.isFileURL }.map {
    URL(fileURLWithPath: $0.standardizedFileURL.path, isDirectory: false)
  }.filter { seen.insert($0.path).inserted }
}

private let linkedFileRegex = try! NSRegularExpression(pattern: #"\]\((/[^)\n]+|file:///[^)\n]+)\)"#)
private let lineAnchorRegex = try! NSRegularExpression(pattern: #"#L[0-9]+(?:-L?[0-9]+)?$"#)

func linkedFiles(_ text: String) -> [URL] {
  guard text.contains("](") else { return [] }
  return uniqueFiles(
    linkedFileRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
      guard let range = Range(match.range(at: 1), in: text) else { return nil }
      let path = String(text[range])
      if path.hasPrefix("file:///") { return URL(string: path) }
      let local = lineAnchorRegex.stringByReplacingMatches(
        in: path, range: NSRange(path.startIndex..., in: path), withTemplate: "")
      return URL(fileURLWithPath: local.removingPercentEncoding ?? local, isDirectory: false)
    })
}

func extraPaths(_ files: [URL], in text: String) -> [String] {
  guard !files.isEmpty else { return [] }
  let inline = Set(linkedFiles(text).map(\.path))
  return uniqueFiles(files).map(\.path).filter { !inline.contains($0) && !text.contains($0) }
}

enum Draft {
  static func validateFiles(_ files: [URL]) throws {
    for file in files {
      guard file.isFileURL,
        (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
        FileManager.default.isReadableFile(atPath: file.path)
      else { throw Fail("无法读取 \(file.lastPathComponent)，请重新添加。") }
    }
  }
}
