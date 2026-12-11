import Foundation
import SQLite3

// Access is serialized by MailService. No connection to Apple's mail database.
nonisolated final class MailIndex {
    private var db:OpaquePointer?
    private let transient = unsafeBitCast(-1, to:sqlite3_destructor_type.self)
    static var folder:URL {
        FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("com.codingshadows.Orbit-MCP/MailPlus4")
    }
    init(memory:Bool=false) throws {
        var path=":memory:"
        if !memory {
            let folder=Self.folder
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:folder.path)
            path=folder.appendingPathComponent("metadata.sqlite").path
        }
        guard sqlite3_open_v2(path,&db,SQLITE_OPEN_READWRITE|SQLITE_OPEN_CREATE|SQLITE_OPEN_NOMUTEX|SQLITE_OPEN_NOFOLLOW,nil)==SQLITE_OK else {throw fail()}
        if !memory {try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:path)}
        sqlite3_busy_timeout(db,300)
        try exec("""
        PRAGMA trusted_schema=OFF;
        PRAGMA temp_store=MEMORY;
        PRAGMA secure_delete=ON;
        CREATE TABLE IF NOT EXISTS msg(acc TEXT,box TEXT,mid INTEGER,received REAL,sent REAL,rd INTEGER,replied INTEGER,words TEXT,payload TEXT,seen REAL,PRIMARY KEY(acc,box,mid));
        CREATE INDEX IF NOT EXISTS recent ON msg(received DESC);
        CREATE TABLE IF NOT EXISTS scope(acc TEXT,box TEXT,total INTEGER,cursor INTEGER,started REAL,head REAL,PRIMARY KEY(acc,box));
        """)
    }
    deinit {sqlite3_close(db)}
    private func fail() -> MailError { .scriptError("Orbit metadata cache error \(sqlite3_errcode(db))") }
    private func exec(_ sql:String) throws {guard sqlite3_exec(db,sql,nil,nil,nil)==SQLITE_OK else {throw fail()}}
    private func run(_ sql:String,_ args:[String?]=[],_ row:([String]) throws -> Void = {_ in}) throws {
        var st:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&st,nil)==SQLITE_OK else {throw fail()}
        defer {sqlite3_finalize(st)}
        guard sqlite3_bind_parameter_count(st)==args.count else {throw fail()}
        for (i,v) in args.enumerated() {
            let n=Int32(i+1)
            let rc = v.map {sqlite3_bind_text(st,n,$0,-1,transient)} ?? sqlite3_bind_null(st,n)
            guard rc==SQLITE_OK else {throw fail()}
        }
        while true {
            let rc=sqlite3_step(st)
            if rc==SQLITE_DONE {return}
            guard rc==SQLITE_ROW else {throw fail()}
            try row((0..<sqlite3_column_count(st)).map { col in
                sqlite3_column_text(st,col).map { String(cString:$0) } ?? ""
            })
        }
    }
    func retainAccounts(_ accounts:[(String,String)]) throws {
        var removed=[(String,String)]()
        try run("SELECT acc,box FROM scope") { row in
            if !accounts.contains(where: { $0.0 == row[0] && $0.1 == row[1] }) {removed.append((row[0],row[1]))}
        }
        for (account,box) in removed {
            try run("DELETE FROM msg WHERE acc=? AND box=?",[account,box])
            try run("DELETE FROM scope WHERE acc=? AND box=?",[account,box])
        }
    }
    func progress(_ a:String,_ b:String) throws -> (cursor:Int,started:Double,head:Double,total:Int) {
        var x=(0,0.0,0.0,0)
        try run("SELECT cursor,started,head,total FROM scope WHERE acc=? AND box=?",[a,b]) {r in
            x=(Int(r[0]) ?? 0,Double(r[1]) ?? 0,Double(r[2]) ?? 0,Int(r[3]) ?? 0)
        }
        return x
    }
    func store(_ page:MailPage,_ acc:String,_ box:String,_ offset:Int,_ refresh:Bool, _ ids:[Int]) throws {
        guard ids.count == page.items.count,!page.mailboxChanged else {throw MailError.scriptError("Unstable Mail page")}
        let old=try progress(acc,box)
        let now=Date().timeIntervalSince1970
        let delta=page.totalInMailbox-old.total
        let start=offset==0 && !refresh ? now : old.started
        let cursor=refresh ? max(0,old.cursor+delta) : (page.nextOffset ?? 0)
        try exec("BEGIN IMMEDIATE")
        do {
            for (i,m) in page.items.enumerated() {
                let payload=String(decoding:try JSONEncoder().encode(m),as:UTF8.self)
                try run("INSERT OR REPLACE INTO msg VALUES(?,?,?,?,?,?,?,?,?,?)",
                    [acc,box,String(ids[i]),m.dateReceived.map{String($0.timeIntervalSince1970)},m.dateSent.map{String($0.timeIntervalSince1970)},m.isRead ? "1":"0",m.wasRepliedTo.map{$0 ? "1":"0"},(m.subject+" "+m.sender).lowercased(),payload,String(now)])
            }
            if !refresh && page.nextOffset==nil && start>0 {
                try run("DELETE FROM msg WHERE acc=? AND box=? AND seen<?",[acc,box,String(start)])
            }
            try run("INSERT OR REPLACE INTO scope VALUES(?,?,?,?,?,?)",[acc,box,String(page.totalInMailbox),String(cursor),String(start),String(offset==0 ? now : old.head)])
            try exec("COMMIT")
        } catch {try? exec("ROLLBACK");throw error}
    }
    func search(_ q:MailService.SearchQuery,_ start:Date?,_ end:Date?) throws -> MailPage {
        var conditions=[String](), args=[String?]()
        func add(_ c:String,_ v:String) {conditions.append(c);args.append(v)}
        if let a=q.account,!a.isEmpty {add("acc=?",a)}
        if let b=q.mailbox,!b.isEmpty && b.lowercased() != "inbox" {add("box=?",b)}
        var p=MailPage(items:[],scanned:0,totalInMailbox:0,nextOffset:nil)
        p.source="local-index"
        p.coverage=[]
        let scope=conditions.isEmpty ? "" : " WHERE "+conditions.joined(separator:" AND ")
        try run("SELECT s.acc,s.box,s.total,s.head,(SELECT count(*) FROM msg m WHERE m.acc=s.acc AND m.box=s.box) FROM scope s"+scope,args) {r in
            p.totalInMailbox += Int(r[2]) ?? 0
            p.coverage?.append(IndexCoverage(account:r[0],mailbox:r[1],indexed:Int(r[4]) ?? 0,total:Int(r[2]) ?? 0,headUpdated:Date(timeIntervalSince1970:Double(r[3]) ?? 0)))
        }
        let scopeArgs=args
        let field=q.dateField=="sent" ? "sent":"received"
        if let start {add(field+">=?",String(start.timeIntervalSince1970))}
        if let end {add(field+"<?",String(end.timeIntervalSince1970))}
        if let query=q.query,!query.isEmpty {add("instr(words,?)>0",query.lowercased())}
        if q.unreadOnly {add("rd=?","0")}
        let base=scope.isEmpty ? " WHERE " : scope+" AND "
        if start != nil || end != nil {try run("SELECT count(*) FROM msg"+base+field+" IS NULL",scopeArgs){r in p.unknownDates=Int(r[0]) ?? 0}}
        if q.replied != nil {try run("SELECT count(*) FROM msg"+base+"replied IS NULL",scopeArgs){r in p.unknownReplyStatus=Int(r[0]) ?? 0}}
        if let replied=q.replied {add("replied=?",replied ? "1":"0")}
        let limit=min(100,max(1,q.limit))
        let whereSQL=conditions.isEmpty ? "" : " WHERE "+conditions.joined(separator:" AND ")
        var matched=0
        let sqlPaging = q.mimeType == nil && q.minBytes == nil
        let sqlLimit = sqlPaging ? " LIMIT \(limit+1) OFFSET \(q.offset)" : ""
        try run("SELECT payload FROM msg"+whereSQL+" ORDER BY "+field+" DESC,acc,box,mid DESC"+sqlLimit,args) {r in
            if p.nextOffset != nil {return}
            let m=try JSONDecoder().decode(MessageSummary.self,from:Data(r[0].utf8))
            p.scanned+=1
            if q.mimeType != nil || q.minBytes != nil {
                guard let files=m.attachments else {p.unknownAttachments+=1;return}
                if files.contains(where: { (q.minBytes != nil && $0.sizeBytes == nil) || (q.mimeType != nil && $0.mimeType.isEmpty) }) {p.unknownAttachments+=1}
                guard files.contains(where:{f in
                    (q.mimeType.map{$0.lowercased()==f.mimeType.lowercased()} ?? true) &&
                    (q.minBytes.map{(f.sizeBytes ?? -1) >= $0} ?? true)
                }) else {return}
            }
            matched+=1
            if !sqlPaging && matched<=q.offset {return}
            if p.items.count==limit {p.nextOffset=q.offset+limit;return}
            p.items.append(m)
        }
        return p
    }
}
struct IndexCoverage:Codable,Sendable {
    let account:String
    let mailbox:String
    let indexed:Int
    let total:Int
    let headUpdated:Date
}
