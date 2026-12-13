import AppKit
import UniformTypeIdentifiers

func uniqueFiles(_ urls: [URL]) -> [URL] {
  var seen = Set<String>()
  return urls.filter { $0.isFileURL }.map {
    URL(fileURLWithPath: $0.standardizedFileURL.path, isDirectory: false)
  }.filter { seen.insert($0.path).inserted }
}
func sourceFiles(_ content: [JSON]) -> [URL] {
  var found = [URL]()
  for part in content {
    if ["localImage", "localFile"].contains(part["type"] as? String ?? ""),
      let path = part["path"] as? String, path.hasPrefix("/")
    {
      found.append(URL(fileURLWithPath: path))
    }
    guard let text = (part["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      text.hasPrefix("# Files mentioned by the user:")
        || text.hasPrefix("# Files pasted by the user:")
    else { continue }
    for line in text.split(whereSeparator: \.isNewline) {
      if line == "## My request:" { break }
      if line.hasPrefix("## "), let range = line.range(of: ": /", options: .backwards) {
        found.append(URL(fileURLWithPath: String(line[line.index(before: range.upperBound)...])))
      }
    }
  }
  return uniqueFiles(found)
}
func linkedFiles(_ text: String) -> [URL] {
  let pattern = #"\]\((/[^)\n]+|file:///[^)\n]+)\)"#
  guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
  return uniqueFiles(
    re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
      guard let range = Range(match.range(at: 1), in: text) else { return nil }
      let path = String(text[range])
      if path.hasPrefix("file:///") { return URL(string: path) }
      let local = path.replacingOccurrences(
        of: #"#L[0-9]+(?:-L?[0-9]+)?$"#, with: "", options: .regularExpression)
      return URL(fileURLWithPath: local.removingPercentEncoding ?? local, isDirectory: false)
    })
}
func extraPaths(_ files: [URL], in text: String) -> [String] {
  let inline = Set(linkedFiles(text).map(\.path))
  return uniqueFiles(files).map(\.path).filter { !inline.contains($0) && !text.contains($0) }
}
struct Draft {
  let body: String
  let images: [URL]

  init(text: String, files: [URL]) {
    var images = [URL]()
    var documents = [URL]()
    for file in uniqueFiles(files) {
      if UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true,
        NSImage(contentsOf: file) != nil
      {
        images.append(file)
      } else {
        documents.append(file)
      }
    }
    let paths = extraPaths(documents, in: text)
    self.images = images
    body =
      paths.isEmpty
      ? text
      : text.trimmingCharacters(in: .newlines) + "\n\n【本机附件】\n" + paths.joined(separator: "\n")
        + "\n\n"
  }
  static func validateFiles(_ files: [URL]) throws {
    for file in files {
      guard file.isFileURL,
        (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
        FileManager.default.isReadableFile(atPath: file.path)
      else { throw Fail("无法读取 \(file.lastPathComponent)，请重新添加。") }
    }
  }
}
