import AppKit
import ImageIO
import SwiftUI
import QuickLook
import UniformTypeIdentifiers

private let previewOptions: [CFString: Any] = [
  kCGImageSourceCreateThumbnailFromImageAlways: true,
  kCGImageSourceCreateThumbnailWithTransform: true,
]
private let thumbnailCache: NSCache<NSString, CGImage> = {
  let cache = NSCache<NSString, CGImage>()
  cache.countLimit = 128
  cache.totalCostLimit = 32 * 1024 * 1024
  return cache
}()
private let fileIconCache: NSCache<NSString, NSImage> = {
  let cache = NSCache<NSString, NSImage>()
  cache.countLimit = 256
  return cache
}()

private func thumbnailCacheKey(_ url: URL, pixels: Int) -> NSString {
  let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?
    .timeIntervalSinceReferenceDate) ?? 0
  return "\(url.path)|\(mtime)|\(pixels)" as NSString
}

func cachedImagePreview(_ url: URL, pixels: Int) -> CGImage? {
  thumbnailCache.object(forKey: thumbnailCacheKey(url, pixels: pixels))
}

func imagePreview(_ url: URL, pixels: Int) -> CGImage? {
  let useCache = pixels <= 512
  let key = useCache ? thumbnailCacheKey(url, pixels: pixels) : nil
  if let key, let hit = thumbnailCache.object(forKey: key) { return hit }
  guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
  var options = previewOptions
  options[kCGImageSourceThumbnailMaxPixelSize] = pixels
  guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
    return nil
  }
  if let key {
    thumbnailCache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
  }
  return image
}

private func cachedFileIcon(for url: URL) -> NSImage {
  let ext = url.pathExtension.lowercased()
  let key = (ext.isEmpty ? url.path : "ext:" + ext) as NSString
  if let hit = fileIconCache.object(forKey: key) { return hit }
  let icon = NSWorkspace.shared.icon(forFile: url.path)
  fileIconCache.setObject(icon, forKey: key)
  return icon
}

private func encodePNG(_ image: CGImage) -> Data? {
  let out = NSMutableData()
  guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
    return nil
  }
  CGImageDestinationAddImage(dest, image, nil)
  guard CGImageDestinationFinalize(dest) else { return nil }
  return out as Data
}

private func prepareImagePNG(_ data: Data) -> Data? {
  guard let source = CGImageSourceCreateWithData(data as CFData, nil),
    CGImageSourceGetCount(source) > 0
  else { return nil }
  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
  let orientation = (props?[kCGImagePropertyOrientation] as? Int) ?? 1
  if orientation == 1, let uti = CGImageSourceGetType(source) as String?, uti == UTType.png.identifier {
    return data
  }
  guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, previewOptions as CFDictionary)
    ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
  else { return nil }
  return encodePNG(image)
}

func readableFile(_ url: URL) -> Bool {
  url.isFileURL && (url.host ?? "").isEmpty
    && (try? url.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey])).map {
      $0.isRegularFile == true && $0.isReadable == true
    } == true
}

private let supportedImageTypes = Set(CGImageSourceCopyTypeIdentifiers() as? [String] ?? [])

func isChatImage(_ url: URL) -> Bool {
  guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
  return type.conforms(to: .image) && supportedImageTypes.contains(type.identifier)
}

// Only files selected for this question become image inputs. Historical references
// stay paths so a later turn never silently re-reads a changed local file.
extension Question {
  func inputParts(gemini: Bool) throws -> [JSON] {
    var parts: [JSON] = [["type": "text", "text": body]]
    for url in images {
      if gemini {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let uti = CGImageSourceGetType(source) as String?,
          uti == UTType.png.identifier || uti == UTType.jpeg.identifier,
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let w = props[kCGImagePropertyPixelWidth] as? Int,
          let h = props[kCGImagePropertyPixelHeight] as? Int,
          max(w, h) <= 4096,
          ((props[kCGImagePropertyOrientation] as? Int) ?? 1) == 1,
          let raw = try? Data(contentsOf: url), !raw.isEmpty
        {
          let mime = uti == UTType.jpeg.identifier ? "image/jpeg" : "image/png"
          parts.append(["type": "image", "mimeType": mime, "data": raw.base64EncodedString()])
          continue
        }
        guard let image = imagePreview(url, pixels: 4096),
          let data = encodePNG(image)
        else { throw Fail("无法读取图片 " + url.lastPathComponent) }
        parts.append(["type": "image", "mimeType": "image/png", "data": data.base64EncodedString()])
      } else {
        parts.append(["type": "localImage", "path": url.path])
      }
    }
    return parts
  }
}

extension Room {
  static func imageDirectory(_ id: UUID) -> URL {
    base.appendingPathComponent("PastedImages", isDirectory: true)
      .appendingPathComponent(id.uuidString, isDirectory: true)
  }

  func addFiles(_ files: [URL]) {
    do {
      try Draft.validateFiles(files)
      attachments = uniqueFiles(attachments + files)
      fileProblem = ""
    } catch {
      fileProblem = (error as? Fail)?.description ?? "无法添加文件。"
    }
  }

  private static func writeImagePNG(_ data: Data, roomID: UUID) throws -> URL {
    guard let png = prepareImagePNG(data) else { throw Fail("无法读取粘贴的图片。") }
    let directory = Self.imageDirectory(roomID)
    let file = directory.appendingPathComponent("截图-" + UUID().uuidString + ".png")
    do {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      try png.write(to: file, options: .atomic)
      return file
    } catch { throw Fail("无法保存粘贴的图片。") }
  }

  func addImage(_ data: Data) {
    do {
      let file = try Self.writeImagePNG(data, roomID: id)
      addFiles([file])
    } catch {
      fileProblem = (error as? Fail)?.description ?? "无法保存粘贴的图片。"
    }
  }

  func removeAttachment(_ url: URL) {
    attachments.removeAll { $0 == url }
    fileProblem = ""
    if url.deletingLastPathComponent().standardizedFileURL.path
      == Self.imageDirectory(id).standardizedFileURL.path,
      !discussion.lines.contains(where: { $0.files?.contains(url) == true })
    {
      try? FileManager.default.removeItem(at: url)
    }
  }

  func pasteAttachments(_ board: NSPasteboard) -> Bool {
    let files = (board.pasteboardItems ?? []).compactMap { item -> URL? in
      guard let raw = item.string(forType: .fileURL), let url = URL(string: raw),
        url.isFileURL
      else { return nil }
      return url
    }
    if !files.isEmpty {
      addFiles(files)
      return true
    }
    guard board.availableType(from: [.png, .tiff]) != nil,
      let data = board.data(forType: .png) ?? board.data(forType: .tiff)
    else { return false }
    addImage(data)
    return true
  }

  func dropAttachments(_ providers: [NSItemProvider]) -> Bool {
    let items = providers.compactMap { provider -> (NSItemProvider, String)? in
      let name =
        provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        ? UTType.fileURL.identifier
        : provider.registeredTypeIdentifiers.first {
          UTType($0)?.conforms(to: .image) == true
        }
      return name.map { (provider, $0) }
    }
    guard !items.isEmpty else { return false }
    loadingFiles += items.count
    let roomID = id
    var outcomes = [Result<URL, Fail>?](repeating: nil, count: items.count)
    let group = DispatchGroup()
    for (i, item) in items.enumerated() {
      group.enter()
      item.0.loadDataRepresentation(forTypeIdentifier: item.1) { data, _ in
        let result: Result<URL, Fail> = {
          guard let data else { return .failure(Fail("部分文件读取失败。")) }
          if item.1 == UTType.fileURL.identifier {
            guard let file = URL(dataRepresentation: data, relativeTo: nil), file.isFileURL else {
              return .failure(Fail("无法读取文件路径。"))
            }
            return .success(file)
          }
          do { return .success(try Self.writeImagePNG(data, roomID: roomID)) }
          catch { return .failure((error as? Fail) ?? Fail("无法保存粘贴的图片。")) }
        }()
        DispatchQueue.main.async {
          outcomes[i] = result
          group.leave()
        }
      }
    }
    group.notify(queue: .main) { [self] in
      loadingFiles -= items.count
      guard groups.rooms[id] === self else { return }
      var problem = ""
      var added = [URL]()
      for outcome in outcomes {
        switch outcome {
        case .success(let file): added.append(file)
        case .failure(let err): problem = err.description
        case nil: problem = "部分文件读取失败。"
        }
      }
      if !added.isEmpty {
        addFiles(added)
        if !fileProblem.isEmpty { problem = fileProblem }
      }
      fileProblem = problem
      groups.save(self)
    }
    return true
  }
}

struct AttachmentStrip: View {
  let files: [URL]
  var reply = false
  @State private var preview: URL?
  @State private var missing = false
  var remove: ((URL) -> Void)?

  var tileSize: CGSize? {
    guard files.contains(where: isChatImage) else { return nil }
    return reply ? CGSize(width: 160, height: 112) : CGSize(width: 112, height: 84)
  }

  var body: some View {
    let tile = tileSize
    ScrollView(.horizontal) {
      HStack(spacing: 8) {
        ForEach(files, id: \.self) { file in
          HStack(spacing: 8) {
            Button {
              guard readableFile(file) else { missing = true; return }
              preview = file
            } label: {
              FileThumbnail(file: file, tile: tile)
                .frame(width: tile?.width, height: tile?.height)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("预览 " + file.lastPathComponent)
              .contextMenu {
                Button("在访达中显示") {
                  NSWorkspace.shared.activateFileViewerSelecting([file])
                }
              }
            if let remove {
              Button {
                remove(file)
              } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
                  .foregroundStyle(.secondary).frame(width: 22, height: 24).contentShape(
                    Rectangle())
              }.buttonStyle(.plain).accessibilityLabel("移除 " + file.lastPathComponent)
            }
          }.padding(6).background(
            Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10)
          )
          .help(file.path)
        }
      }
    }.scrollIndicators(.hidden).defaultScrollAnchor(remove == nil && !reply ? .trailing : .leading)
      .quickLookPreview($preview, in: files)
      .alert("无法预览文件", isPresented: $missing) {
        Button("好", role: .cancel) {}
      } message: { Text("文件已移动、已删除或无法读取。") }
  }
}

private struct FileThumbnail: View {
  let file: URL
  let tile: CGSize?
  @State private var thumbnail: CGImage?
  var body: some View {
    if let tile, isChatImage(file) {
      let pixels = tile.width > 112 ? 384 : 256
      let shown = thumbnail ?? cachedImagePreview(file, pixels: pixels)
      Group {
        if let shown {
          Image(decorative: shown, scale: 2).resizable().scaledToFit()
        } else {
          Image(systemName: "photo").foregroundStyle(.secondary)
        }
      }.clipShape(RoundedRectangle(cornerRadius: 5))
        .task(id: file) {
          if let hit = cachedImagePreview(file, pixels: pixels) {
            thumbnail = hit
            return
          }
          let url = file
          thumbnail = await Task.detached(priority: .utility) { imagePreview(url, pixels: pixels) }
            .value
        }
    } else {
      let icon = Image(nsImage: cachedFileIcon(for: file)).resizable()
      let name = Text(verbatim: file.lastPathComponent).font(.system(size: 13, weight: .medium))
        .truncationMode(.middle)
      if tile != nil {
        VStack(spacing: 6) {
          icon.frame(width: 36, height: 36)
          name.lineLimit(2).multilineTextAlignment(.center)
        }
      } else {
        HStack(spacing: 8) {
          icon.frame(width: 28, height: 28)
          name.lineLimit(1).frame(maxWidth: 180)
        }
      }
    }
  }
}

// Resolve on click as well as on receipt. Older messages may have no saved attachments.
struct ReplyFileLinks: ViewModifier {
  let roots: [URL]
  @State private var problem: String?

  func body(content: Content) -> some View {
    content.environment(\.openURL, OpenURLAction { link in
      guard link.scheme == nil || link.isFileURL else { return .systemAction }
      guard let file = ReplyFiles.localFile(link, roots: roots) else {
        problem = "找不到可读取的文件，或多个工作文件夹中存在同一路径。\n\(link.path)"
        return .discarded
      }
      guard !FileManager.default.isExecutableFile(atPath: file.path) else {
        problem = "无法从回答中直接运行可执行文件。\n\(file.path)"
        return .discarded
      }
      let config = NSWorkspace.OpenConfiguration()
      config.promptsUserIfNeeded = false
      NSWorkspace.shared.open(file, configuration: config) { _, error in
        if let error {
          DispatchQueue.main.async { problem = error.localizedDescription + "\n" + file.path }
        }
      }
      return .handled
    })
    .alert("无法打开文件", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
      Button("好", role: .cancel) {}
    } message: { Text(verbatim: problem ?? "") }
  }
}

// Collect only outputs belonging to one completed answer. Never scan the
// folder for recently changed files or infer attachments from tool inputs.
struct ReplyFiles {
  private enum Output {
    case file(URL)
    case embedded(String, String)
  }
  private var outputs = [Output]()

  mutating func codex(_ item: JSON) {
    guard item["type"] as? String == "imageGeneration",
      item["status"] as? String == "completed" else { return }
    if let path = item["savedPath"] as? String, path.hasPrefix("/"),
      readableFile(URL(fileURLWithPath: path)) {
      outputs.append(.file(URL(fileURLWithPath: path)))
    } else if let data = item["result"] as? String {
      outputs.append(.embedded("image/png", data))
    }
  }

  mutating func gemini(_ part: JSON) {
    switch part["type"] as? String {
    case "image":
      if let data = part["data"] as? String, let mime = part["mimeType"] as? String {
        outputs.append(.embedded(mime, data))
      }
    case "resource", "resource_link":
      let resource = part["resource"] as? JSON ?? part
      if let data = resource["blob"] as? String, let mime = resource["mimeType"] as? String {
        outputs.append(.embedded(mime, data))
      } else if let uri = resource["uri"] as? String, uri.hasPrefix("file:///"),
        let url = URL(string: uri) {
        outputs.append(.file(url))
      }
    default: break
    }
  }

  private static let documents: Set<String> = [
    "pdf","txt","md","csv","tsv","json","doc","docx","xls","xlsx","ppt","pptx",
    "rtf","pages","numbers","key","odt","ods","odp","tex","zip"
  ]

  private static func resolveRoots(_ roots: [URL]) -> [(url: URL, prefix: String)] {
    roots.map { root in
      let dir = root.resolvingSymlinksInPath().path
      return (root, dir == "/" ? "/" : dir + "/")
    }
  }

  static func localFile(_ link: URL, roots: [URL]) -> URL? {
    localFile(link, resolvedRoots: resolveRoots(roots))
  }

  private static func localFile(_ link: URL, resolvedRoots: [(url: URL, prefix: String)]) -> URL? {
    guard link.scheme == nil || link.isFileURL, (link.host ?? "").isEmpty,
      !link.absoluteString.hasPrefix("//") else { return nil }
    let path = link.path
    guard !path.isEmpty, !path.contains("\0"), !path.hasPrefix("//") else { return nil }
    if path.hasPrefix("/") {
      guard link.isFileURL || link.absoluteString.hasPrefix("/") else { return nil }
      let file = URL(fileURLWithPath: path, isDirectory: false)
      return readableFile(file) ? file : nil
    }
    guard !link.isFileURL else { return nil }
    let matches = resolvedRoots.compactMap { entry -> URL? in
      let file = entry.url.appendingPathComponent(path, isDirectory: false).standardizedFileURL
      guard file.resolvingSymlinksInPath().path.hasPrefix(entry.prefix),
        readableFile(file) else { return nil }
      return file
    }
    return matches.count == 1 ? matches[0] : nil
  }

  private static func save(_ mime: String, _ data: String, in directory: URL) -> URL? {
    guard data.utf8.count <= 48 * 1024 * 1024,
      let bytes = Data(base64Encoded: data), !bytes.isEmpty,
      var type = UTType(mimeType: mime) else { return nil }
    if type.conforms(to: .image) {
      guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
        CGImageSourceGetCount(source) > 0, let uti = CGImageSourceGetType(source),
        let actual = UTType(uti as String), actual.conforms(to: .image) else { return nil }
      type = actual
    }
    guard let ext = type.preferredFilenameExtension,
      type.conforms(to: .image) || documents.contains(ext) else { return nil }
    let url = directory.appendingPathComponent("附件-" + UUID().uuidString).appendingPathExtension(ext)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      try bytes.write(to: url, options: .atomic)
      return url
    } catch { return nil }
  }

  private static let resolveRegex = try! NSRegularExpression(
    pattern: #"\]\(<?([^)\n>]+)>?\)|\x60([^\x60\n]+)\x60|(?:^|[\s：:（])((?:file:///|/)[^\s，。；）)]+)"#)

  func resolve(_ text: String, room: UUID, roots: [URL] = []) -> [URL] {
    var files = outputs.compactMap { output -> URL? in
      switch output {
      case .file(let url): return readableFile(url) ? url : nil
      case .embedded(let mime, let data): return Self.save(mime, data, in: Room.imageDirectory(room))
      }
    }
    let resolvedRoots = Self.resolveRoots(roots)
    let ns = text as NSString
    for match in Self.resolveRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      guard let range = (1...3).map({ match.range(at: $0) }).first(where: { $0.location != NSNotFound }) else { continue }
      var raw = ns.substring(with: range)
      if range == match.range(at: 3) {
        while let last = raw.last, ".,;".contains(last) { raw.removeLast() }
      }
      // Preserve existing escapes in mixed paths such as 论文%201.pdf.
      // In a bare or quoted path, # and ? are literal filename characters.
      let isLink = range == match.range(at: 1) || raw.hasPrefix("file:///")
      let allowed = CharacterSet.urlPathAllowed.union(CharacterSet(charactersIn: isLink ? "%?#" : "%"))
      guard let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed),
        let link = URL(string: encoded) else { continue }
      let ext = link.pathExtension.lowercased()
      guard Self.documents.contains(ext) || UTType(filenameExtension: ext)?.conforms(to: .image) == true else { continue }
      if let file = Self.localFile(link, resolvedRoots: resolvedRoots) { files.append(file) }
    }
    return uniqueFiles(files)
  }
}
