import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Archive paths are virtual. Ask Launch Services for the type artwork only,
/// without opening an entry or consulting the filesystem for a same-named file.
@MainActor
enum FileListIconStore {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 160
        return cache
    }()

    static func type(for item: FileItem) -> UTType {
        if item.isDirectory { return .folder }
        let ext = item.url.pathExtension.lowercased()
        if !ext.isEmpty, ext.utf8.count <= 64,
           let type = UTType(filenameExtension: ext), !type.isDynamic {
            return type
        }
        // Launch Services may only offer a dynamic type before an app has
        // registered the extension. Keep standard document families distinct.
        switch ext {
        case "pdf": return .pdf
        case "jpg", "jpeg": return .jpeg
        case "png": return .png
        case "txt": return .plainText
        case "docx": return UTType(importedAs: "org.openxmlformats.wordprocessingml.document", conformingTo: .data)
        case "xlsx": return UTType(importedAs: "org.openxmlformats.spreadsheetml.sheet", conformingTo: .data)
        case "pptx": return UTType(importedAs: "org.openxmlformats.presentationml.presentation", conformingTo: .data)
        default: return FileItem.archiveExtensions.contains(ext) ? .zip : .data
        }
    }

    // Two files sharing a suffix can have entirely different Finder artwork.
    // Only real paths enter this cache. Virtual entries always use type artwork.
    private static let local: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 384
        return cache
    }()

    static func localKey(_ item: FileItem) -> String? {
        guard !item.fromArchive else { return nil }
        return "\(item.modified.timeIntervalSinceReferenceDate)|\(item.url.path)"
    }

    static func resolve(_ item: FileItem) async -> NSImage {
        guard let key = localKey(item) else { return image(for: item) }
        if let hit = local.object(forKey: key as NSString) { return hit }
        let url = item.url
        let icon = await Task.detached(priority: .utility) {
            NSWorkspace.shared.icon(forFile: url.path)
        }.value
        local.setObject(icon, forKey: key as NSString)
        return icon
    }

    static func image(for item: FileItem) -> NSImage {
        if let key = localKey(item), let hit = local.object(forKey: key as NSString) {
            return hit
        }
        let ext = item.url.pathExtension.lowercased()
        let key = (item.isDirectory ? "folder" : "file:" + (ext.utf8.count <= 64 ? ext : "")) as NSString
        if let icon = cache.object(forKey: key) { return icon }
        let icon = NSWorkspace.shared.icon(for: type(for: item))
        cache.setObject(icon, forKey: key)
        return icon
    }
}

struct FileListIcon: View {
    let item: FileItem
    @State private var loaded: (key: String, icon: NSImage)?

    var body: some View {
        let key = FileListIconStore.localKey(item)
        let icon = loaded?.key == key ? loaded?.icon : nil
        Image(nsImage: icon ?? FileListIconStore.image(for: item))
            .renderingMode(.original)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
            .task(id: key) {
                guard let key, !Task.isCancelled else { return }
                let resolved = await FileListIconStore.resolve(item)
                guard !Task.isCancelled else { return }
                loaded = (key, resolved)
            }
    }
}
