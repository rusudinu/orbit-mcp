//
//  MailService.swift
//  Orbit MCP
//
//  Apple Mail has no public framework for sandboxed apps, so we drive it
//  through AppleScript (same approach as NotesService). Each call runs a
//  self-contained script via NSAppleScript and parses a JSON result.
//
//  Mail messages have no globally-addressable identifier, so we expose an
//  opaque `id` that encodes the account name, mailbox name, and Mail's
//  per-mailbox integer message id. `get`/`mark`/`delete` decode it to relocate
//  the message.
//

import Foundation
import AppKit

actor MailService {

    private var index:MailIndex?
    private var accounts:[(String,String)] = []
    private var nextBox=0
    private var listUpdated=Date.distantPast
    private var backoff=[String:Date]()

    func closeIndex() {
        index=nil
        accounts=[]
        backoff=[:]
        listUpdated = .distantPast
    }

    func syncStep() async throws -> String {
        try Task.checkCancellation()
        if index==nil { index=try MailIndex() }
        guard let index else {return "Off"}
        if accounts.isEmpty || Date().timeIntervalSince(listUpdated)>900 {
            let folders=try await listMailboxes()
            try Task.checkCancellation()
            accounts=folders.accounts.compactMap { a in
                guard let inbox=a.mailboxes.first(where:{["inbox","входящие"].contains($0.lowercased())}) else {return nil}
                return (a.name,inbox)
            }
            try index.retainAccounts(accounts)
            listUpdated=Date()
        }
        guard !accounts.isEmpty else {return "No inboxes"}
        let now=Date().timeIntervalSince1970
        for _ in accounts.indices {
            let (a,b)=accounts[nextBox % accounts.count]
            nextBox=(nextBox+1)%accounts.count
            let k=a+"\n"+b
            if (backoff[k] ?? .distantPast)>Date() {continue}
            let progress=try index.progress(a,b)
            let refresh=progress.cursor>0 && now-progress.head>300
            if progress.cursor==0 && now-progress.head<300 {continue}
            let offset=refresh ? 0 : progress.cursor
            do {
                var query=SearchQuery(account:a,mailbox:b,limit:5,offset:offset,scanLimit:5)
                query.indexStep=true
                let page=try await search(query)
                try Task.checkCancellation()
                let ids=try page.items.map{try decodeRef($0.id).id}
                let headOnly=refresh && page.nextOffset != nil && abs(page.totalInMailbox-progress.total)<5
                try index.store(page,a,b,offset,headOnly,ids)
                let older=page.items.last?.dateReceived.map{now-$0.timeIntervalSince1970>30*86400} ?? false
                if older && !refresh {backoff[k]=Date().addingTimeInterval(45)}
                return "\(nextBox == 0 ? accounts.count : nextBox)/\(accounts.count) · \(offset+ids.count)/\(page.totalInMailbox)"
            } catch {
                backoff[k]=Date().addingTimeInterval(90)
                throw error
            }
        }
        return "Waiting"
    }


    // Apple events carry dates, booleans and text without manually constructing JSON.
    private func readEvent(_ source: String) async throws -> MailValue {
        try await MainActor.run {
            guard let script = NSAppleScript(source: source) else { throw MailError.scriptError("Cannot load Mail script") }
            var error: NSDictionary?
            let result = script.executeAndReturnError(&error)
            if let error {
                let code = error["NSAppleScriptErrorNumber"] as? Int ?? -1
                if code == -1743 || code == -1744 { throw MailError.accessDenied("Allow Orbit to control Mail in Automation.") }
                throw MailError.scriptError("Mail read failed (\(code)): \(error["NSAppleScriptErrorMessage"] as? String ?? "Apple event failed")")
            }
            return MailValue(result)
        }
    }

    func listMailboxes() async throws -> MailStructure {
        let result = try await readEvent("""
        tell application "Mail"
            set rowsOut to {}
            repeat with a in accounts
                set boxesOut to {}
                repeat with bx in mailboxes of a
                    set n to missing value
                    try
                        set n to unread count of bx
                    end try
                    set end of boxesOut to {name of bx, n}
                end repeat
                set end of rowsOut to {name of a, boxesOut}
            end repeat
            return rowsOut
        end tell
        """)
        guard result.isList else { throw MailError.scriptError("Invalid account list") }
        return MailStructure(accounts: result.list.map { a in
            let counts = a[1].list.map { MailCount(mailbox: $0[0].text, unread: $0[1].number.flatMap { $0 >= 0 ? $0 : nil }) }
            return MailAccount(name: a[0].text, mailboxes: counts.map(\.mailbox), unreadCounts: counts)
        }.sorted { $0.name < $1.name })
    }

    struct SearchQuery {
        var account: String? = nil
        var mailbox: String? = nil
        var query: String? = nil
        var unreadOnly = false
        var limit = 25
        var start: String? = nil
        var end: String? = nil
        var replied: Bool? = nil
        var searchBody = false
        var offset = 0
        var scanLimit: Int? = nil
        var dateField = "received"
        var useIndex = false
        var mimeType:String? = nil
        var minBytes:Int? = nil
        var indexStep = false
    }

    func search(_ q: SearchQuery) async throws -> MailPage {
        func parse(_ s: String?) throws -> Date? {
            guard let s else { return nil }
            guard let d = parseISODate(s) else { throw MailError.invalidInput("Expected ISO 8601 date with timezone") }
            return d
        }
        let start = try parse(q.start), end = try parse(q.end)
        if let start, let end, start >= end { throw MailError.invalidInput("start must precede end") }
        guard (0...10000000).contains(q.offset), ["received","sent"].contains(q.dateField) else { throw MailError.invalidInput("Invalid offset or dateField") }
        if q.useIndex || q.mimeType != nil || q.minBytes != nil {
            guard !q.searchBody else { throw MailError.invalidInput("Body searches require live Mail.") }
            guard let index,!accounts.isEmpty else {throw MailError.invalidInput("Enable Local Inbox Index in Orbit and wait for sync.") }
            return try index.search(q,start,end)
        }
        let unified = isUnifiedScope(account: q.account, mailbox: q.mailbox)
        if unified, let box = q.mailbox, !box.isEmpty, Self.unifiedMailboxes[box.lowercased()] == nil { throw MailError.invalidInput("A custom mailbox requires an account") }
        let box = mailboxExpr(account: q.account, mailbox: q.mailbox)
        let limit = min(100,max(1,q.limit))
        let needle = q.query ?? ""
        let body = q.searchBody && !needle.isEmpty
        let span = min(body ? 25 : 300,max(1,q.scanLimit ?? (body ? 10 : max(50,limit))))
        var out = MailPage(items: [], scanned: 0, totalInMailbox: 0, nextOffset: nil)
        let clock = ContinuousClock()
        let began = clock.now
        var preferRows = body || q.indexStep
        while out.scanned < span && out.items.count < limit {
            try Task.checkCancellation()
            let lo = q.offset + out.scanned + 1
            let plain = needle.isEmpty && !q.unreadOnly && q.replied == nil && start == nil && end == nil && (!unified || q.account == nil)
            if out.scanned > 0 && began.duration(to:clock.now) > .seconds(12) { break }
            let size = body ? 3 : (preferRows ? 6 : 25)
            var hi = lo + min(size,span-out.scanned,plain ? limit-out.items.count : size) - 1
            var data: MailValue
            do {
                data = try await readEvent(preferRows || lo == hi ? rowScript(box,lo,hi,body,q.indexStep) : batchScript(box,lo,hi))
                if data[2].text == "changed" && out.scanned > 0 { out.mailboxChanged = true; break }
                if !preferRows && (data[2].available || data[1].list.contains(where: {
                    $0[0].number == nil || $0[3].flag == nil || $0[8].text.isEmpty || $0[9].text.isEmpty
                })) {
                    preferRows = true
                    hi = min(hi, lo + 5)
                    data = try await readEvent(rowScript(box,lo,hi,body,q.indexStep))
                }
            } catch MailError.scriptError(let detail) where detail.contains("Mailbox changed") {
                if out.scanned > 0 { out.mailboxChanged = true; break }
                preferRows = true
                hi = min(hi, lo + 5)
                data = try await readEvent(rowScript(box,lo,hi,body,q.indexStep))
            }
            if out.scanned > 0 && data[0].number != out.totalInMailbox { out.mailboxChanged = true; break }
            guard let total = data[0].number, data[1].isList else { throw MailError.scriptError("Invalid Mail page") }
            out.totalInMailbox = total
            if lo > total { break }
            let rows = data[1].list
            guard rows.count == min(hi,total)-lo+1 else { throw MailError.scriptError("Mailbox changed. Retry this page.") }
            for row in rows {
                let pos = q.offset + out.scanned + 1
                out.scanned += 1
                guard let mid = row[0].number, mid > 0, let read = row[3].flag, !row[8].text.isEmpty, !row[9].text.isEmpty else { throw MailError.scriptError("Mail returned incomplete message metadata at \(pos)") }
                if let account = q.account, !account.isEmpty, account != row[8].text { continue }
                if q.unreadOnly && read { continue }
                if let replied = q.replied {
                    guard let flag = row[7].flag else { out.unknownReplyStatus += 1; continue }
                    if replied != flag { continue }
                }
                if start != nil || end != nil {
                    guard let d = row[q.dateField == "sent" ? 5 : 6].date else { out.unknownDates += 1; continue }
                    if let start, d < start { continue }
                    if let end, d >= end { continue }
                }
                if !needle.isEmpty && ![row[1].text,row[2].text].contains(where: { $0.localizedCaseInsensitiveContains(needle) }) {
                    if !body { continue }
                    guard row[10].available else { out.unavailableBodies += 1; continue }
                    if !row[10].text.localizedCaseInsensitiveContains(needle) { continue }
                }
                let ref = MailMessageRef(account: row[8].text,mailbox: row[9].text,id: mid,source:q.mailbox,unified:unified,position:pos)
                out.items.append(MessageSummary(id:encodeRef(ref),account:ref.account,mailbox:ref.mailbox,subject:row[1].text,sender:row[2].text,dateSent:row[5].date,dateReceived:row[6].date,isRead:read,isFlagged:row[4].flag ?? false,wasRepliedTo:row[7].flag,attachments:q.indexStep ? Self.decodeFiles(row[11]) : nil))
                if out.items.count == limit { break }
            }
            if q.offset + out.scanned >= total { break }
        }
        if q.offset + out.scanned < out.totalInMailbox { out.nextOffset = q.offset + out.scanned }
        return out
    }

    // Keep an individual message together when range queries would repeatedly
    // traverse a large IMAP mailbox or when requesting rich text.
    private func rowScript(_ box:String,_ lo:Int,_ hi:Int,_ body:Bool,_ indexStep:Bool) -> String {
        """
        tell application "Mail"
            set bx to \(box)
            set numMsgs to count of messages of bx
            set loIx to \(lo)
            set hiIx to \(hi)
            if hiIx > numMsgs then set hiIx to numMsgs
            if loIx > hiIx then return {numMsgs, {}}
            set orbitResolved to {}
            try
                set orbitResolved to get messages loIx thru hiIx of bx
                if (count of orbitResolved) is not (hiIx - loIx + 1) then set orbitResolved to {}
                if (count of orbitResolved) > 0 then
                    if (id of item 1 of orbitResolved) is not (id of message loIx of bx) then set orbitResolved to {}
                end if
            on error
                set orbitResolved to {}
            end try
            set rowsOut to {}
            repeat with orbitIx from loIx to hiIx
                if (count of orbitResolved) > 0 then
                    set orbitMsg to item (orbitIx - loIx + 1) of orbitResolved
                else
                    set orbitMsg to get message orbitIx of bx
                end if
                set orbitID to id of orbitMsg
                set orbitBox to mailbox of orbitMsg
                set orbitAcc to name of (account of orbitBox)
                set orbitName to name of orbitBox
                set orbitSent to missing value
                set orbitGot to missing value
                set orbitReply to missing value
                set orbitText to missing value
                try
                    set orbitSent to date sent of orbitMsg
                end try
                try
                    set orbitGot to date received of orbitMsg
                end try
                try
                    set orbitReply to was replied to of orbitMsg
                end try
                \(body ? "try\nset orbitText to (content of orbitMsg) as text\nend try" : "")
                set orbitMetadata to missing value
                \(indexStep ? Self.attachmentScript("orbitMsg") : "")
                \(indexStep ? "set orbitMetadata to orbitReadFilesout" : "")
                set orbitRow to {orbitID, subject of orbitMsg, sender of orbitMsg, read status of orbitMsg, flagged status of orbitMsg, orbitSent, orbitGot, orbitReply, orbitAcc, orbitName, orbitText, orbitMetadata}
                if (id of orbitMsg) is not orbitID then error "Mailbox changed during lookup"
                set end of rowsOut to orbitRow
            end repeat
            if (id of message loIx of bx) is not (item 1 of item 1 of rowsOut) then error "Mailbox changed during lookup"
            return {numMsgs, rowsOut}
        end tell
        """
    }

    // Apple Mail may resolve each indexed request by walking an entire IMAP
    // folder. Read bounded columns and reject mixed pages after a resync.
    private func batchScript(_ box:String,_ lo:Int,_ hi:Int) -> String {
        let fields = ["id","subject","sender","read status","flagged status","date sent","date received","was replied to","name of account of mailbox","name of mailbox"]
        let columns = fields.enumerated().map { j,prop in
            """
            set col\(j) to get \(prop) of messages loIx thru hiIx of bx
            if class of col\(j) is not list then error "Not a list"
            if (count of col\(j)) is not (hiIx - loIx + 1) then error "Wrong column size"
            """
        }.joined(separator:"\n")
        let values = fields.indices.map { "(item j of col\($0))" }.joined(separator:", ")
        return """
        tell application "Mail"
            set bx to \(box)
            set numMsgs to count of messages of bx
            set loIx to \(lo)
            set hiIx to \(hi)
            if hiIx > numMsgs then set hiIx to numMsgs
            if loIx > hiIx then return {numMsgs, {}}
            try
                \(columns)
                set orbitCheckIDs to get id of messages loIx thru hiIx of bx
                if orbitCheckIDs is not equal to col0 then return {numMsgs, {}, "changed"}
                if (get id of message loIx of bx) is not (item 1 of col0) then error "Range order mismatch"
                set rowsOut to {}
                repeat with j from 1 to (hiIx - loIx + 1)
                    set end of rowsOut to {\(values)}
                end repeat
                return {numMsgs, rowsOut}
            on error errText number errCode
                if errCode is -1743 or errCode is -1744 or errCode is -1712 then error errText number errCode
                return {numMsgs, {}, "fallback"}
            end try
        end tell
        """
    }
    private static func attachmentScript(_ variable:String) -> String {
        """
            set orbitNeedsHeader to false
            set orbitReadFilesout to missing value
            set orbitFileCount to missing value
            try
                set orbitFileCount to count of mail attachments of \(variable)
            end try
            set orbitNames to {}
            if orbitFileCount is missing value or orbitFileCount is 0 then
                try
                    set orbitNames to get name of every mail attachment of \(variable)
                    if class of orbitNames is list then set orbitFileCount to count of orbitNames
                end try
            end if
            if orbitFileCount is not missing value then
                set orbitReadFilesout to {}
                repeat with orbitFileIndex from 1 to orbitFileCount
                    set orbitFilename to missing value
                    set orbitMime to missing value
                    set orbitSize to missing value
                    set orbitLocal to missing value
                    try
                        set orbitFilename to name of mail attachment orbitFileIndex of \(variable)
                    end try
                    if orbitFilename is missing value then
                        try
                            set orbitFilename to item orbitFileIndex of orbitNames
                        end try
                    end if
                    try
                        set orbitMime to MIME type of mail attachment orbitFileIndex of \(variable)
                    end try
                    try
                        set orbitSize to file size of mail attachment orbitFileIndex of \(variable)
                    end try
                    try
                        set orbitLocal to downloaded of mail attachment orbitFileIndex of \(variable)
                    end try
                    if orbitMime is missing value or orbitMime is "" or orbitMime is "application/octet-stream" then set orbitNeedsHeader to true
                    set end of orbitReadFilesout to {orbitFilename, orbitMime, orbitSize, orbitLocal}
                end repeat
            end if
        """
    }

    func getMessage(id: String) async throws -> Message {
        let ref = try decodeRef(id)
        let r = try await readEvent("""
        tell application "Mail"
            \(readLocation(ref))
            set orbitReadTos to {}
            set orbitReadCopies to {}
            set orbitReadSentat to missing value
            set orbitReadGotat to missing value
            set orbitReadRepliedflag to missing value
            set orbitReadHdr to missing value
            set orbitReadNetid to missing value
            set orbitReadFilesout to missing value
            try
                set orbitReadTos to address of every to recipient of m
            end try
            try
                set orbitReadCopies to address of every cc recipient of m
            end try
            try
                set orbitReadSentat to date sent of m
            end try
            try
                set orbitReadGotat to date received of m
            end try
            try
                set orbitReadRepliedflag to was replied to of m
            end try
            try
                set orbitReadNetid to message id of m
            end try
            try
                set orbitReadHdr to all headers of m
            end try
            set orbitReadBodytext to content of m as text
            \(Self.attachmentScript("m"))
            set orbitRaw to ""
            if orbitNeedsHeader then
                try
                    if (message size of m) ≤ 2097152 then set orbitRaw to source of m as text
                end try
            end if
            set orbitReadResultrow to {subject of m, sender of m, orbitReadTos, orbitReadCopies, orbitReadSentat, orbitReadGotat, read status of m, flagged status of m, orbitReadBodytext, orbitReadRepliedflag, orbitReadNetid, orbitReadHdr, orbitReadFilesout, orbitRaw}
            if (id of m) is not \(ref.id) then return "__NOT_FOUND__"
            return orbitReadResultrow
        end tell
        """)
        if r.text == "__NOT_FOUND__" { throw MailError.notFound("Message moved or no longer available. Search again.") }
        guard r.list.count >= 13, let read = r[6].flag, r[8].available else { throw MailError.scriptError("Incomplete Mail response") }
        let links = Self.links(r[11].text)
        let files = Self.decodeFiles(r[12],headers:MailMIME.parts(r[13].text))
        let net = r[10].text.trimmingCharacters(in:CharacterSet(charactersIn:"<> \r\n\t"))
        return Message(id:id,account:ref.account,mailbox:ref.mailbox,subject:r[0].text,sender:r[1].text,to:r[2].list.map(\.text),cc:r[3].list.map(\.text),dateSent:r[4].date,dateReceived:r[5].date,isRead:read,isFlagged:r[7].flag ?? false,content:r[8].text,wasRepliedTo:r[9].flag,messageID:net.isEmpty ? nil : net,inReplyTo:links["in-reply-to"]?.last,references:links["references"] ?? [],attachments:files,attachmentCount:files?.count,attachmentStatus:MailFile.status(files))
    }

    static func decodeFiles(_ raw:MailValue,headers:[String:Set<String>]=[:]) -> [MailFile]? {
        guard raw.isList else { return nil }
        return raw.list.map { item in
            MailMIME.resolve(MailFile(name:item[0].text, mimeType:item[1].text, sizeBytes:item[2].number.flatMap { $0 >= 0 ? $0 : nil }, downloaded:item[3].flag),headers)
        }
    }

    static func links(_ raw:String) -> [String:[String]] {
        let unfolded = raw.replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\r",with:"\n").replacingOccurrences(of:"\n[ \t]+",with:" ",options:.regularExpression)
        var out = [String:[String]]()
        for line in unfolded.components(separatedBy:"\n") {
            if line.isEmpty { break }
            let parts = line.split(separator:":",maxSplits:1)
            guard parts.count==2 else { continue }
            let key = parts[0].lowercased()
            guard key=="in-reply-to" || key=="references" else { continue }
            for token in parts[1].split(separator:"<").dropFirst() {
                if let end = token.firstIndex(of:">") { out[key,default:[]].append(String(token[..<end])) }
            }
        }
        return out
    }

    struct SendInput {
        var to: [String]
        var cc: [String] = []
        var bcc: [String] = []
        var subject: String
        var body: String
        /// Optional sender. Must match a configured account's email, e.g.
        /// "Me <me@example.com>" or "me@example.com".
        var from: String? = nil
    }

    func send(_ input: SendInput) async throws {
        let recipients = input.to.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !recipients.isEmpty else {
            throw MailError.invalidInput("At least one 'to' recipient is required.")
        }
        let subjectEsc = escapeForAS(input.subject)
        let bodyEsc = escapeForAS(input.body)

        func recipientLines(_ addresses: [String], kind: String) -> String {
            addresses
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { "make new \(kind) at end of \(kind)s with properties {address:\"\(escapeForAS($0))\"}" }
                .joined(separator: "\n        ")
        }
        let toLines = recipientLines(recipients, kind: "to recipient")
        let ccLines = recipientLines(input.cc, kind: "cc recipient")
        let bccLines = recipientLines(input.bcc, kind: "bcc recipient")
        let senderLine: String
        if let from = input.from, !from.trimmingCharacters(in: .whitespaces).isEmpty {
            senderLine = "set sender of newMessage to \"\(escapeForAS(from))\""
        } else {
            senderLine = ""
        }

        let script = """
        tell application "Mail"
            set newMessage to make new outgoing message with properties {subject:"\(subjectEsc)", content:"\(bodyEsc)", visible:false}
            \(senderLine)
            tell newMessage
                \(toLines)
                \(ccLines)
                \(bccLines)
            end tell
            send newMessage
            return "ok"
        end tell
        """
        let result = try await runScript(script).trimmingCharacters(in: .whitespacesAndNewlines)
        if result != "ok" {
            throw MailError.scriptError("Mail did not confirm the message was sent.")
        }
    }

    func mark(id: String, read: Bool?, flagged: Bool?) async throws -> MessageSummary {
        guard read != nil || flagged != nil else {
            throw MailError.invalidInput("Provide 'read' and/or 'flagged' to change.")
        }
        let ref = try decodeRef(id)
        let locate = locateBlock(ref)
        var sets = ""
        if let read { sets += "set read status of m to \(read)\n            " }
        if let flagged { sets += "set flagged status of m to \(flagged)\n            " }
        let script = """
        tell application "Mail"
            \(locate)
            \(sets)
            return "ok"
        end tell
        """
        let result = try await runScript(script).trimmingCharacters(in: .whitespacesAndNewlines)
        if result == "__NOT_FOUND__" {
            throw MailError.notFound("No message for identifier '\(id)'.")
        }
        // Re-read so the caller sees the updated flags.
        let message = try await getMessage(id: id)
        return MessageSummary(
            id: message.id,
            account: message.account,
            mailbox: message.mailbox,
            subject: message.subject,
            sender: message.sender,
            dateSent: message.dateSent,
            dateReceived: message.dateReceived,
            isRead: message.isRead,
            isFlagged: message.isFlagged, wasRepliedTo: message.wasRepliedTo
        )
    }

    func deleteMessage(id: String) async throws {
        let ref = try decodeRef(id)
        let locate = locateBlock(ref)
        let script = """
        tell application "Mail"
            \(locate)
            delete m
            return "ok"
        end tell
        """
        let result = try await runScript(script).trimmingCharacters(in: .whitespacesAndNewlines)
        if result == "__NOT_FOUND__" {
            throw MailError.notFound("No message for identifier '\(id)'.")
        }
    }

    // MARK: AppleScript runner

    private func runScript(_ source: String) async throws -> String {
        try await Task.detached(priority: .userInitiated) { () throws -> String in
            try await MainActor.run { () throws -> String in
                guard let script = NSAppleScript(source: source) else {
                    throw MailError.scriptError("Could not initialise AppleScript.")
                }
                var error: NSDictionary?
                let descriptor = script.executeAndReturnError(&error)
                if let error {
                    let code = (error["NSAppleScriptErrorNumber"] as? Int) ?? -1
                    let message = (error["NSAppleScriptErrorMessage"] as? String) ?? "AppleScript error"
                    if code == -1743 || code == -1744 {
                        throw MailError.accessDenied(
                            "Mail automation permission was denied. Open System Settings → Privacy & Security → Automation and allow Orbit MCP to control Mail."
                        )
                    }
                    if code == -600 || code == -609 {
                        throw MailError.accessDenied("Mail is not running. Open Mail once and try again.")
                    }
                    throw MailError.scriptError("Mail script failed (\(code)): \(message)")
                }
                return descriptor.stringValue ?? ""
            }
        }.value
    }

    // MARK: Helpers

    private static let unifiedMailboxes: [String: String] = [
        "inbox": "inbox",
        "sent": "sent mailbox",
        "drafts": "drafts mailbox",
        "junk": "junk mailbox",
        "trash": "trash mailbox"
    ]

    /// True when `search` will fall back to a unified (cross-account) mailbox,
    /// meaning an account filter must be applied in the loop.
    private func isUnifiedScope(account: String?, mailbox: String?) -> Bool {
        if let acc = account, !acc.isEmpty, let mb = mailbox, !mb.isEmpty {
            return false // specific mailbox of a specific account
        }
        return true
    }

    /// AppleScript expression resolving to the mailbox to scan.
    private func mailboxExpr(account: String?, mailbox: String?) -> String {
        if let acc = account, !acc.isEmpty, let mb = mailbox, !mb.isEmpty {
            return "(first mailbox of (first account whose name is \"\(escapeForAS(acc))\") whose name is \"\(escapeForAS(mb))\")"
        }
        if let mb = mailbox, let unified = Self.unifiedMailboxes[mb.lowercased()] {
            return unified
        }
        // Default: the unified inbox across all accounts.
        return "inbox"
    }

    /// AppleScript that binds `m` to the referenced message or returns
    /// "__NOT_FOUND__" from the enclosing handler.
    private func readLocation(_ ref: MailMessageRef) -> String {
        let start = max(1,ref.position ?? 1)
        let scope = mailboxExpr(account: ref.unified != false ? nil : ref.account, mailbox: ref.source)
        return """
        set foundItem to false
        try
            set targetBox to \(scope)
            try
                set m to get «class mssg» id \(ref.id) of targetBox
                if (id of m) is \(ref.id) then
                    set actualBox to mailbox of m
                    if (name of actualBox as text) is "\(escapeForAS(ref.mailbox))" and (name of (account of actualBox) as text) is "\(escapeForAS(ref.account))" then set foundItem to true
                end if
            end try
            if not foundItem then
                set maxIndex to count of messages of targetBox
                set lowBound to (\(start) - 25)
                if lowBound < 1 then set lowBound to 1
                if maxIndex > lowBound + 299 then set maxIndex to lowBound + 299
                repeat with k from (lowBound - 1) to maxIndex
                    set idx to k as integer
                    if idx is (lowBound - 1) then
                        set idx to \(start)
                    else if idx is \(start) then
                        set idx to 0
                    end if
                    if idx > 0 and idx ≤ maxIndex then
                        try
                            set m to get message idx of targetBox
                            if (id of m) is \(ref.id) then
                                set actualBox to mailbox of m
                                if (name of actualBox as text) is "\(escapeForAS(ref.mailbox))" and (name of (account of actualBox) as text) is "\(escapeForAS(ref.account))" then
                                    set foundItem to true
                                    exit repeat
                                end if
                            end if
                        on error errText number errCode
                            if errCode is not -1728 then error errText number errCode
                        end try
                    end if
                end repeat
            end if
        on error errText number errCode
            if errCode is not -1728 then error errText number errCode
        end try
        if not foundItem then
            \(locateBlock(ref))
        end if
        """
    }

    private func locateBlock(_ ref: MailMessageRef) -> String {
        return """
        try
            set acc to (first account whose name is "\(escapeForAS(ref.account))")
            set mb to (mailbox "\(escapeForAS(ref.mailbox))" of acc)
            set m to (first message of mb whose id is \(ref.id))
        on error
            return "__NOT_FOUND__"
        end try
        """
    }

    // MARK: Opaque message identifiers

    nonisolated func encodeRef(_ ref: MailMessageRef) -> String {
        let data = (try? JSONEncoder().encode(ref)) ?? Data()
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    nonisolated func decodeRef(_ id: String) throws -> MailMessageRef {
        var b64 = id
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        // Restore base64 padding.
        let remainder = b64.count % 4
        if remainder > 0 { b64 += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: b64),
              let ref = try? JSONDecoder().decode(MailMessageRef.self, from: data) else {
            throw MailError.invalidInput("Invalid message id '\(id)'. Use an id returned by mail_search.")
        }
        guard ref.id > 0, (1...10000300).contains(ref.position ?? 1) else { throw MailError.invalidInput("Invalid Mail reference") }
        return ref
    }

    nonisolated func escapeForAS(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "\\", with: "\\\\")
        out = out.replacingOccurrences(of: "\"", with: "\\\"")
        return out
    }

    nonisolated func parseISODate(_ s: String) -> Date? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: trimmed) { return d }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: trimmed)
    }
}

// MARK: - DTOs

nonisolated struct MailMessageRef: Codable, Sendable {
    let account: String
    let mailbox: String
    let id: Int
    var source: String? = nil
    var unified: Bool? = nil
    var position: Int? = nil
}

nonisolated struct MailStructure: Codable, Sendable {
    let accounts: [MailAccount]
}

nonisolated struct MailAccount: Codable, Sendable {
    let name: String
    let mailboxes: [String]
    let unreadCounts: [MailCount]
}

nonisolated struct MessageSummary: Codable, Sendable {
    let id: String
    let account: String
    let mailbox: String
    let subject: String
    let sender: String
    let dateSent: Date?
    let dateReceived: Date?
    let isRead: Bool
    let isFlagged: Bool
    var wasRepliedTo: Bool? = nil
    var attachments:[MailFile]? = nil
}

nonisolated struct Message: Codable, Sendable {
    let id: String
    let account: String
    let mailbox: String
    let subject: String
    let sender: String
    let to: [String]
    let cc: [String]
    let dateSent: Date?
    let dateReceived: Date?
    let isRead: Bool
    let isFlagged: Bool
    let content: String
    let wasRepliedTo: Bool?
    let messageID: String?
    let inReplyTo: String?
    let references: [String]
    let attachments: [MailFile]?
    let attachmentCount: Int?
    let attachmentStatus: String
}

nonisolated enum MailError: LocalizedError {
    case accessDenied(String)
    case notFound(String)
    case invalidInput(String)
    case scriptError(String)

    var errorDescription: String? {
        switch self {
        case .accessDenied(let m), .notFound(let m), .invalidInput(let m), .scriptError(let m): return m
        }
    }

    var mcpCode: Int {
        switch self {
        case .accessDenied: return -32031
        case .notFound: return -32032
        case .invalidInput: return -32602
        case .scriptError: return -32033
        }
    }
}

nonisolated struct MailCount: Codable, Sendable { let mailbox:String; let unread:Int? }
nonisolated struct MailFile: Codable, Sendable { let name:String; var mimeType:String; let sizeBytes:Int?; let downloaded:Bool?
    var mimeSource = "unknown"
    static func status(_ files:[MailFile]?) -> String {
        guard let files else { return "unavailable" }
        if files.isEmpty { return "none" }
        return files.contains { $0.name.isEmpty || $0.mimeType.isEmpty || $0.sizeBytes == nil || $0.downloaded == nil } ? "partial" : "complete"
    }
}
nonisolated struct MailPage: Codable, Sendable {
    var items:[MessageSummary]
    var scanned:Int
    var totalInMailbox:Int
    var nextOffset:Int?
    var unknownDates = 0
    var unknownReplyStatus = 0
    var unavailableBodies = 0
    var mailboxChanged = false
    var source = "live"
    var coverage:[IndexCoverage]? = nil
    var unknownAttachments = 0
}
nonisolated struct MailValue: Sendable {
    var list:[MailValue] = []
    var isList = false
    var available = false
    var text = ""
    var date:Date?
    var flag:Bool?
    var number:Int? { Int(text) }
    subscript(_ i:Int) -> MailValue { list.indices.contains(i) ? list[i] : MailValue() }
    init() {}
    init(_ d:NSAppleEventDescriptor) {
        // AppleScript missing value (msng) differs from a zero count or false flag.
        if d.descriptorType == 0x6d736e67 || d.descriptorType == typeNull ||
            (d.descriptorType == typeType && d.typeCodeValue == 0x6d736e67) { return }
        available = true
        switch d.descriptorType {
        case typeAEList:
            isList = true
            for i in 0..<d.numberOfItems { list.append(d.atIndex(i+1).map(MailValue.init) ?? MailValue()) }
        case typeLongDateTime: date = d.dateValue
        case typeBoolean,typeTrue,typeFalse: flag = d.booleanValue
        case typeSInt32: text = String(d.int32Value)
        default: text = d.stringValue ?? ""
        }
    }
}
