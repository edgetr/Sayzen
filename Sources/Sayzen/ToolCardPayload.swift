import Foundation

/// Tool cards are built from MCP result envelopes, not arbitrary JSON.
/// Local records are translated only when a supported card has honest semantics.
enum ToolCardPayload {
    static func make(serverID: String,toolName: String,result: String,isError: Bool = false) -> [String:Any] {
        let parsed = result.data(using:.utf8).flatMap { try? JSONSerialization.jsonObject(with:$0,options:[.fragmentsAllowed]) }
        if var envelope = parsed as? [String:Any],isEnvelope(envelope) {
            if isError { envelope["isError"] = true }
            return envelope
        }
        var envelope: [String:Any] = ["content":[["type":"text","text":result]]]
        if let parsed { envelope["structuredContent"] = parsed }
        if isError { envelope["isError"] = true; return envelope }
        if serverID == "sayzen",toolName == "search_history",let records = parsed as? [[String:Any]] {
            let items = records.compactMap(historyItem)
            if !items.isEmpty { attach(to:&envelope,original:records,items:items,kind:"messages",shape:"list",pointer:"/items",title:"Saved history",provider:"Sayzen") }
        } else if serverID == "system",toolName == "clipboard_history",let records = parsed as? [[String:Any]] {
            let items = records.compactMap(clipboardItem)
            if !items.isEmpty { attach(to:&envelope,original:records,items:items,kind:"messages",shape:"list",pointer:"/items",title:"Clipboard history",provider:"Sayzen") }
        } else if serverID == "web",toolName == "youtube_summary",let record = parsed as? [String:Any],let item = videoItem(record) {
            attach(to:&envelope,original:record,items:item,kind:"media",shape:"detail",pointer:"/items",title:"YouTube",provider:"YouTube")
        }
        return envelope
    }
    private static func isEnvelope(_ value: [String:Any]) -> Bool {
        if value["structuredContent"] != nil || value["_meta"] != nil || value["isError"] is Bool { return true }
        guard let content = value["content"] as? [[String:Any]] else { return false }
        return content.allSatisfy { $0["type"] is String }
    }
    private static func attach(to envelope: inout [String:Any],original: Any,items: Any,kind: String,shape: String,pointer: String,title: String,provider: String) {
        envelope["structuredContent"] = ["result":original,"items":items]
        envelope["_meta"] = ["com.sayzen/card":["kind":kind,"shape":shape,"at":pointer,"title":title,"provider":provider]]
    }
    private static func text(_ value: Any?,limit: Int = 2000) -> String? {
        guard let value = value as? String else { return nil }
        let cleaned = value.trimmingCharacters(in:.whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : String(cleaned.prefix(limit))
    }
    private static func historyItem(_ record: [String:Any]) -> [String:Any]? {
        guard let snippet = text(record["transcript"],limit:500) ?? text(record["answer"],limit:500) else { return nil }
        var item: [String:Any] = ["from":"Local history","snippet":snippet]
        if let answer = text(record["answer"]) { item["body"] = [answer] }
        if let date = text(record["date"],limit:100) { item["at"] = date }
        return item
    }
    private static func clipboardItem(_ record: [String:Any]) -> [String:Any]? {
        let copied = text(record["text"],limit:500)
        let files = (record["files"] as? [[String:Any]] ?? []).compactMap { file -> String? in
            text(file["name"],limit:200) ?? (file["path"] as? String).flatMap { text(URL(fileURLWithPath:$0).lastPathComponent,limit:200) }
        }
        let image = record["image"] as? [String:Any]
        var imageLabel: String?
        if let image {
            if let width = image["width"] as? Int,let height = image["height"] as? Int,width > 0,height > 0 { imageLabel = "Copied image · \(width) × \(height)" }
            else { imageLabel = "Copied image" }
        }
        guard let snippet = copied ?? (!files.isEmpty ? String(files.joined(separator:", ").prefix(500)) : imageLabel) else { return nil }
        var item: [String:Any] = ["from":"Clipboard","snippet":snippet]
        if let content = text(record["text"]) { item["body"] = [content] }
        if let date = text(record["copied_at"],limit:100) { item["at"] = date }
        if !files.isEmpty { item["attachments"] = files.prefix(10).map { ["name":$0] } }
        return item
    }
    private static func videoItem(_ record: [String:Any]) -> [String:Any]? {
        guard let raw = record["url"] as? String,let url = URL(string:raw),url.scheme == "https",url.user == nil,url.password == nil,
              let host = url.host?.lowercased(),["youtube.com","www.youtube.com","m.youtube.com","youtu.be"].contains(host) else { return nil }
        let id = host == "youtu.be" ? url.pathComponents.dropFirst().first : URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems?.first(where:{$0.name == "v"})?.value
        let title = text(record["title"],limit:500) ?? id.flatMap { text("YouTube video " + $0,limit:500) } ?? "YouTube video"
        var item: [String:Any] = ["kind":"video","title":title,"url":raw]
        if let id,!id.isEmpty { item["id"] = String(id.prefix(2000)) }
        if let status = text(record["caption_status"],limit:300) { item["subtitle"] = status }
        return item
    }
}
