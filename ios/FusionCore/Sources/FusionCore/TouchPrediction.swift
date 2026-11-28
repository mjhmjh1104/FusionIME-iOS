import Foundation
import CSQLite

/// A single read-only worker, independent of the live conversion engines. New
/// requests replace queued work, so fast typing cannot build up a work backlog.
/// Completions run on the worker queue and may be omitted for superseded jobs.
public final class TouchPredictionQueue:@unchecked Sendable {
    private struct Job {
        let mode:InputMode,prefix:String,keys:[KeySpec],candidates:[Candidate]
        let completion:([String:Double])->Void
    }
    private let queue=DispatchQueue(label:"FusionIME.touchPrediction",qos:.userInitiated)
    private let lock=NSLock()
    private var pending:Job?
    private var running=false,releaseRequested=false
    // Accessed only serially on queue, including the SQLite connection.
    private var predictor:TouchPredictor?
    public init() {}
    public func request(mode:InputMode,prefix:String,keys:[KeySpec],candidates:[Candidate]=[],completion:@escaping ([String:Double])->Void) {
        lock.lock()
        pending=Job(mode:mode,prefix:prefix,keys:keys,candidates:candidates,completion:completion)
        let start = !running;running=true
        lock.unlock()
        if start { queue.async { self.drain() } }
    }
    public func releaseResources() {
        lock.lock();pending=nil;releaseRequested=true
        let start = !running;running=true
        lock.unlock()
        if start { queue.async { self.drain() } }
    }
    private func drain() {
        while true {
            lock.lock()
            let job=pending,release=releaseRequested
            pending=nil;releaseRequested=false
            if job==nil && !release { running=false;lock.unlock();return }
            lock.unlock()
            if release { predictor=nil }
            if let job {
                let predictor=self.predictor ?? TouchPredictor();self.predictor=predictor
                job.completion(predictor.weights(mode:job.mode,prefix:job.prefix,keys:job.keys,candidates:job.candidates))
            }
        }
    }
}

/// Read-only, dictionary-derived character probabilities. Kept separate from
/// conversion sessions: evaluating a possible key must never edit or learn text.
final class TouchLanguageModel {
    private var db:OpaquePointer?
    private var statement:OpaquePointer?
    private var cache:[String:[String:Double]]=[:]
    private var order:[String]=[]
    var available:Bool { db != nil }
    init(url:URL? = Bundle.module.url(forResource:"touch-model",withExtension:"sqlite",subdirectory:"Resources")) {
        guard let url,sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,nil)==SQLITE_OK else {
            sqlite3_close(db);db=nil;return
        }
        sqlite3_exec(db,"PRAGMA cache_size=-256; PRAGMA mmap_size=0; PRAGMA query_only=ON",nil,nil,nil)
        if sqlite3_prepare_v2(db,"SELECT next,probability FROM grams WHERE mode=? AND context=?",-1,&statement,nil) != SQLITE_OK {
            sqlite3_finalize(statement);statement=nil
            sqlite3_close(db);db=nil
        }
    }
    deinit { sqlite3_finalize(statement);sqlite3_close(db) }
    func distribution(_ mode:String,_ context:String)->[String:Double] {
        let key=mode+"\0"+context
        if let value=cache[key] { return value }
        guard let statement else { return [:] }
        sqlite3_reset(statement);sqlite3_clear_bindings(statement)
        defer { sqlite3_reset(statement) }
        let transient=unsafeBitCast(-1,to:sqlite3_destructor_type.self)
        sqlite3_bind_text(statement,1,mode,-1,transient);sqlite3_bind_text(statement,2,context,-1,transient)
        var result:[String:Double]=[:]
        while sqlite3_step(statement)==SQLITE_ROW {
            if let text=sqlite3_column_text(statement,0) { result[String(cString:text)]=sqlite3_column_double(statement,1) }
        }
        // Bound only the reusable cache, not vocabulary or conversion searches.
        if order.count>=256 { cache.removeValue(forKey:order.removeFirst()) }
        order.append(key);cache[key]=result;return result
    }
    static func normalize(_ text:String,mode:String)->String {
        var text=text.lowercased()
        if mode=="japanese" {
            text=String(String.UnicodeScalarView(text.unicodeScalars.map { (0x30a1...0x30f6).contains($0.value) ? UnicodeScalar($0.value-0x60)!:$0 }))
        }
        if mode=="pinyin" { text=text.replacingOccurrences(of:"ü",with:"v") }
        return text.decomposedStringWithCompatibilityMapping
    }
    func probability(_ mode:String,history:String,next:String)->Double {
        var probability=distribution(mode,"")[next] ?? 0.00001
        let units=Array(history.unicodeScalars)
        for count in 1...max(1,min(3,units.count)) where count<=units.count {
            let context=String(String.UnicodeScalarView(units.suffix(count)))
            let values=distribution(mode,context)
            if !values.isEmpty { probability=0.8*(values[next] ?? 0)+0.2*probability }
        }
        return max(0.000001,probability)
    }
    func extensionProbability(mode:String,before:String,after:String)->Double? {
        let old=Array(Self.normalize(before,mode:mode).unicodeScalars),new=Array(Self.normalize(after,mode:mode).unicodeScalars)
        let common=zip(old,new).prefix{$0==$1}.count
        guard common<new.count else { return nil }
        var history="\u{2}"+String(String.UnicodeScalarView(new.prefix(common))),score=0.0
        for scalar in new.dropFirst(common) {
            score+=log(probability(mode,history:history,next:String(scalar)))
            history=String(String.UnicodeScalarView((history+String(scalar)).unicodeScalars.suffix(3)))
        }
        return exp(score/Double(new.count-common))
    }
}

public final class TouchPredictor {
    private let model:TouchLanguageModel
    private struct State:Equatable { let mode:InputMode,prefix:String,keys:[KeySpec],completions:[String] }
    private var last:State?
    private var cached:[String:Double]=[:]
    public init() { model=TouchLanguageModel() }
    public var available:Bool { model.available }
    public func reset() { last=nil;cached=[:] }
    /// Values are positive relative likelihoods, keyed by the displayed key ID.
    /// The caller snapshots them at touch-down, alongside the Shift state.
    public func weights(mode:InputMode,prefix:String,keys:[KeySpec],candidates:[Candidate]=[])->[String:Double] {
        let prefix=Self.contextPrefix(prefix,mode:mode)
        let completions=mode.language.isLatin ? candidates.map(\.text):[]
        let state=State(mode:mode,prefix:prefix,keys:keys,completions:completions)
        if last==state { return cached }
        last=state
        guard mode.language != .emoji,model.available else { cached=[:];return cached }
        let domain=Self.domain(mode)
        let words=completions.map{TouchLanguageModel.normalize($0,mode:domain)}
        var scores:[String:Double]=[:],completion:[String:Double]=[:]
        for key in keys where !key.isSpacer {
            // A kana toggle key represents the same syllable group as its
            // flick counterpart; accent popups on alphabet keys do not.
            let grouped=key.flick || (mode.layout == .kana12 && key.id.hasPrefix("kana"))
            let values=grouped ? key.values:Array(key.values.prefix(1))
            var seen=Set<String>(),total=0.0,bonus=0.0
            for (index,value) in values.enumerated() where !value.isEmpty {
                let projected=Self.project(mode:mode,prefix:prefix,value:value,hint:key.hints.flatMap{$0.indices.contains(index) ? $0[index]:nil})
                for after in projected.after where seen.insert(after).inserted {
                    total += model.extensionProbability(mode:domain,before:projected.before,after:after) ?? 0
                    // Native LatinIME already incorporates word context/history.
                    // Use genuine completions, never spelling replacements, as
                    // additional evidence for the next key.
                    if mode.language.isLatin {
                        let typed=TouchLanguageModel.normalize(projected.before,mode:domain),next=TouchLanguageModel.normalize(after,mode:domain)
                        if next.hasPrefix(typed),next != typed {
                            for (rank,word) in words.enumerated() {
                                if word.hasPrefix(next),word.count>typed.count { bonus += 1/Double(rank+1) }
                            }
                        }
                    }
                }
            }
            scores[key.id]=max(0.000001,total);completion[key.id]=bonus
        }
        let total=scores.values.reduce(0,+),extra=completion.values.reduce(0,+)
        cached=scores.mapValues{$0/max(total,0.000001)}
        if extra>0 {
            for key in cached.keys { cached[key]=0.65*cached[key]!+0.35*(completion[key] ?? 0)/extra }
        }
        return cached
    }
    static func domain(_ mode:InputMode)->String {
        if mode.language == .vietnamese && mode.layout == .qwerty { return "vietnamese-qwerty" }
        return mode.language.rawValue
    }
    static func contextPrefix(_ text:String,mode:InputMode)->String {
        guard mode.language == .pinyin,mode.doublePinyin != .full else { return String(text.suffix(12)) }
        // Keep a double-Pinyin pair intact when discarding old context. Starting
        // at its second key would decode every following pair incorrectly.
        let chars=Array(text),limit=max(0,chars.count-12)
        var index=0,start=0
        while index<limit {
            start=index
            if chars[index].isASCII && chars[index].isLetter && index+1<chars.count &&
                (chars[index+1].isLetter || chars[index+1]==";") { index+=2 }
            else { index+=1 }
        }
        if index==limit { start=index }
        return String(chars.dropFirst(start))
    }
    static func project(mode:InputMode,prefix:String,value:String,hint:String?=nil)->(before:String,after:[String]) {
        switch mode.language {
        case .korean:
            func render(_ input:String)->String {
                HangulComposer.compose(input.unicodeScalars.map { $0.value>=0xf0000 ? Int($0.value & 0xffff) | 0x1000000:Int($0.value) },layout:mode.layout,correctOrders:mode.correctHangulOrder)
            }
            return (render(prefix),[render(prefix+value)])
        case .japanese:
            let before=withoutPendingRomaji(prefix)
            if ["゛","゜","小","*"].contains(value) { return (before,[KanaComposer.modified(before,action:value)]) }
            let input=mode.layout == .godan && hint?.unicodeScalars.contains(where:{(0x3040...0x309f).contains($0.value)}) == true ? hint!:value
            let text=KanaComposer.compose(prefix+input)
            let pending=String(text.reversed().prefix{$0.isASCII && $0.isLetter}.reversed())
            guard !pending.isEmpty else { return (before,[text]) }
            let base=String(text.dropLast(pending.count))
            let matches=Set(KanaComposer.table.filter{$0.key.hasPrefix(pending)}.values)
            // Shorter kana prefixes already include their longer continuations.
            let minimal=matches.filter { value in !matches.contains{$0 != value && value.hasPrefix($0)} }
            return (before,minimal.sorted().map{base+$0})
        case .pinyin:
            return (mode.doublePinyin.expand(prefix).replacingOccurrences(of:"'",with:""),[mode.doublePinyin.expand(prefix+value).replacingOccurrences(of:"'",with:"")])
        case .vietnamese:
            return (prefix,[VietnameseComposer.appending(value,to:prefix,layout:mode.layout)])
        default:
            return (prefix,[prefix+LatinKeyValue.display(value)])
        }
    }
    private static func withoutPendingRomaji(_ text:String)->String {
        String(text.reversed().drop(while:{$0.isASCII && $0.isLetter}).reversed())
    }
}
