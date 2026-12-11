import Foundation
import UniformTypeIdentifiers

nonisolated enum MailMIME {
    static func clean(_ s:String) -> String? {
        let v = s.components(separatedBy:";")[0].trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        guard v.range(of:#"^[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+$"#,options:.regularExpression) != nil else { return nil }
        return v
    }

    static func infer(_ name:String) -> String? {
        let ext = (name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, ext.count <= 30 else {return nil}
        if let type=UTType(filenameExtension:ext), !type.isDynamic, let value=type.preferredMIMEType.flatMap(clean), value != "application/octet-stream" {return value}
        return ["pdf":"application/pdf","png":"image/png","jpg":"image/jpeg","jpeg":"image/jpeg","zip":"application/zip","csv":"text/csv","txt":"text/plain","doc":"application/msword","xls":"application/vnd.ms-excel","docx":"application/vnd.openxmlformats-officedocument.wordprocessingml.document","xlsx":"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet","pptx":"application/vnd.openxmlformats-officedocument.presentationml.presentation"][ext]
    }

    // Match only named MIME parts inside declared multipart boundaries.
    static func parts(_ raw:String) -> [String:Set<String>] {
        guard !raw.isEmpty else {return [:]}
        var parts = [String:Set<String>]()
        var boundaries = Set<String>()
        var fields = [String]()
        var reading = true
        func parameter(_ key:String,_ value:String) -> String? {
            guard let re = try? NSRegularExpression(pattern:"(?i);\\s*"+key+#"(\*?)\s*=\s*(?:"([^"]+)"|([^;\s]+))"#),
                  let m = re.firstMatch(in:value,range:NSRange(value.startIndex...,in:value)),
                  let range = Range(m.range(at:m.range(at:2).location == NSNotFound ? 3 : 2),in:value) else {return nil}
            let v = String(value[range])
            if m.range(at:1).length > 0 {return v.components(separatedBy:"'").last?.removingPercentEncoding}
            return v
        }
        let lines = raw.replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\r",with:"\n").split(separator:"\n",omittingEmptySubsequences:false)
        for line in lines {
            if line.hasPrefix("--"), boundaries.contains(String(line)) {
                reading = true; fields.removeAll(); continue
            }
            guard reading else {continue}
            if !line.isEmpty {
                guard line.utf8.count < 8192, fields.count < 512 else {reading=false; continue}
                if (line.first==" " || line.first=="\t"), !fields.isEmpty {
                    fields[fields.count-1] += " "+line.trimmingCharacters(in:.whitespaces)
                } else {fields.append(String(line))}
                continue
            }
            reading = false
            func field(_ key:String) -> String {
                guard let f = fields.first(where:{$0.lowercased().hasPrefix(key+":")}) else {return ""}
                return String(f.dropFirst(key.count+1)).trimmingCharacters(in:.whitespaces)
            }
            let ct = field("content-type")
            guard let type = clean(ct) else {continue}
            if type.hasPrefix("multipart/"), let boundary=parameter("boundary",ct) {
                boundaries.insert("--"+boundary)
            } else if let file = parameter("filename",field("content-disposition")) ?? parameter("name",ct) {
                parts[file,default:[]].insert(type)
            }
        }
        return parts
    }
    static func resolve(_ file:MailFile, _ parts:[String:Set<String>]) -> MailFile {
        var f=file
        let native=clean(f.mimeType)
        let header=parts[f.name].flatMap { $0.count==1 ? $0.first : nil }
        if let native, native != "application/octet-stream" {f.mimeType=native; f.mimeSource="mail"}
        else if let header, header != "application/octet-stream" {f.mimeType=header; f.mimeSource="header"}
        else if let guessed = infer(f.name) {f.mimeType=guessed; f.mimeSource="extension"}
        else if let native {f.mimeType=native; f.mimeSource="mail"}
        else if let header {f.mimeType=header; f.mimeSource="header"}
        else {f.mimeType="";f.mimeSource="unknown"}
        return f
    }
}
