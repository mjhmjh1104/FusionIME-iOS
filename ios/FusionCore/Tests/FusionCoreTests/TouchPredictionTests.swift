import XCTest
import Darwin
@testable import FusionCore

final class TouchPredictionTests:XCTestCase {
    private let samples:[InputLanguage:String]=[.korean:"ㄷㅐㅎ",.english:"hel",.german:"sch",.spanish:"bue",.french:"bon",.italian:"buo",.portuguese:"bom",.japanese:"にh",.pinyin:"nih",.zhuyin:"ㄓ",.cangjie:"a",.quick:"a",.dayi:"1",.jyutping:"nei",.vietnamese:"ma"]

    func testEveryLanguageAndLayoutHasContextualProbabilitiesAndProtectedCentres() {
        let predictor=TouchPredictor()
        XCTAssertTrue(predictor.available,"Run Scripts/prepare_build.py to generate the touch model")
        for language in InputLanguage.allCases where language != .emoji {
            for layout in language.layouts {
                let mode=InputMode(language:language,layout:layout)
                for shifted in [false,true] {
                    let rows=LayoutCatalog.rows(for:mode,shifted:shifted),keys=rows.flatMap{$0}.filter{!$0.isSpacer}
                    let idle=predictor.weights(mode:mode,prefix:"",keys:keys)
                    let weights=predictor.weights(mode:mode,prefix:samples[language]!,keys:keys)
                    let label="\(language)/\(layout)/\(shifted)"
                    XCTAssertEqual(Set(weights.keys),Set(keys.map(\.id)),label)
                    XCTAssertEqual(weights.values.reduce(0,+),1,accuracy:0.000001,label)
                    XCTAssertTrue(weights.values.allSatisfy{$0.isFinite && $0>0},label)
                    XCTAssertNotEqual(idle,weights,label)
                    var frames:[String:CGRect]=[:]
                    for (y,row) in rows.enumerated() {
                        for (x,key) in row.enumerated() where !key.isSpacer {
                            frames[key.id]=CGRect(x:x*46,y:y*57,width:40,height:50)
                        }
                    }
                    let correction=TouchCorrection()
                    for (id,frame) in frames {
                        XCTAssertEqual(correction.corrected(point:.init(x:frame.midX,y:frame.midY),frames:frames,codes:[:],learn:false,priors:weights),id,label)
                    }
                }
            }
        }
    }

    func testProjectionUsesCompositionRulesInsteadOfAppendingDisplayLetters() {
        func projection(_ language:InputLanguage,_ prefix:String,_ key:String,layout:KeyboardLayout?=nil)->(before:String,after:[String]) {
            TouchPredictor.project(mode:.init(language:language,layout:layout),prefix:prefix,value:key)
        }
        let korean=projection(.korean,"ㄷㅐㅎ","ㅏ")
        XCTAssertEqual(korean.before,"댛");XCTAssertEqual(korean.after,["대하"])
        XCTAssertEqual(projection(.korean,"ㄱㅏㄴ","ㅏ").after,["가나"])
        XCTAssertEqual(projection(.japanese,"にh","o").after,["にほ"])
        XCTAssertTrue(projection(.japanese,"に","h").after.contains("にほ"))
        XCTAssertEqual(projection(.japanese,"は","゛",layout:.kana12).after,["ば"])
        XCTAssertEqual(TouchPredictor.project(mode:.init(language:.japanese,layout:.godan),prefix:"",value:"$",hint:"あっ").after,["あっ"])
        XCTAssertEqual(projection(.vietnamese,"ma","s",layout:.telex).after,["má"])
        XCTAssertEqual(projection(.vietnamese,"ma","1",layout:.vni).after,["má"])
        XCTAssertEqual(projection(.vietnamese,"ma","s",layout:.qwerty).after,["mas"])
        var mode=InputMode(language:.pinyin);mode.doublePinyin = .ziranma
        XCTAssertEqual(TouchPredictor.project(mode:mode,prefix:"ni'h",value:"k").after,["nihao"])
    }

    func testLanguageEvidencePrefersPlausibleContinuationAndLatinCompletions() {
        let model=TouchLanguageModel()
        for (domain,history,likely,unlikely) in [("english","q","u","z"),("german","sch","e","q"),("pinyin","nih","a","q"),("japanese","にほ","ん","ぬ")] {
            XCTAssertGreaterThan(model.probability(domain,history:history,next:likely),model.probability(domain,history:history,next:unlikely),domain)
        }
        let mode=InputMode(language:.english),keys=LayoutCatalog.rows(for:mode).flatMap{$0}
        let predictor=TouchPredictor()
        let baseline=predictor.weights(mode:mode,prefix:"he",keys:keys)
        let completed=predictor.weights(mode:mode,prefix:"he",keys:keys,candidates:[Candidate("hello",reading:"hello")])
        let l=keys.first{$0.values.first=="l"}!.id
        XCTAssertGreaterThan(completed[l]!,baseline[l]!)
    }

    func testKanaToggleAndFlickUseTheSameSyllableGroupProbabilities() {
        let predictor=TouchPredictor()
        var mode=InputMode(language:.japanese,layout:.kana12)
        let flick=predictor.weights(mode:mode,prefix:"に",keys:LayoutCatalog.rows(for:mode).flatMap{$0})
        mode.kanaFlick=false
        let toggle=predictor.weights(mode:mode,prefix:"に",keys:LayoutCatalog.rows(for:mode).flatMap{$0})
        XCTAssertEqual(toggle,flick)
    }

    func testLongDoublePinyinContextPreservesSyllablePairsForEveryScheme() {
        for scheme in DoublePinyin.allCases where scheme != .full {
            var mode=InputMode(language:.pinyin);mode.doublePinyin=scheme
            for input in ["nihknihknihknih", "ni'hkni'hkni'hkni'h", "n;"] {
                let tail=TouchPredictor.contextPrefix(input,mode:mode)
                XCTAssertLessThanOrEqual(tail.count,13)
                for key in ["k","n",";"] {
                    let full=scheme.expand(input+key).replacingOccurrences(of:"'",with:"")
                    let suffix=scheme.expand(tail+key).replacingOccurrences(of:"'",with:"")
                    XCTAssertTrue(full.hasSuffix(suffix),"\(scheme): \(input) + \(key)")
                }
            }
        }
    }

    func testProbabilityMovesOnlyNearbyEdgesAndCannotStealRareKeyCentres() {
        let frames=["a":CGRect(x:0,y:0,width:40,height:50),"b":CGRect(x:46,y:0,width:40,height:50),"far":CGRect(x:120,y:0,width:40,height:50)]
        let correction=TouchCorrection(),towardB=["a":0.000001,"b":1.0,"far":0.000001]
        XCTAssertEqual(correction.corrected(point:.init(x:39,y:25),frames:frames,codes:[:],learn:false,priors:towardB),"b")
        XCTAssertEqual(correction.corrected(point:.init(x:39,y:25),frames:frames,codes:[:],learn:false,priors:["a":1,"b":0.000001]),"a")
        for x in [8,20,32] {
            XCTAssertEqual(correction.corrected(point:.init(x:x,y:25),frames:frames,codes:[:],learn:false,priors:towardB),"a")
        }
        XCTAssertNotEqual(correction.corrected(point:.init(x:43,y:25),frames:frames,codes:[:],learn:false,priors:["far":1]),"far")
        XCTAssertNil(correction.corrected(point:.init(x:103,y:25),frames:frames,codes:[:],learn:false,priors:towardB))
        XCTAssertEqual(correction.corrected(point:.init(x:42,y:25),frames:frames,codes:[:],learn:false,priors:["a":.nan,"b":-1]),"a")
        // Language-based reassignment must not teach the spatial learner that
        // the user physically aimed at the selected neighbouring key.
        for _ in 0..<200 { _=correction.corrected(point:.init(x:39,y:25),frames:frames,codes:["a":"A","b":"B"],learn:true,priors:towardB) }
        XCTAssertEqual(correction.corrected(point:.init(x:39,y:25),frames:frames,codes:["a":"A","b":"B"],learn:false),"a")
    }

    func testUnknownInputAndMissingModelFailSafely() {
        XCTAssertFalse(TouchLanguageModel(url:nil).available)
        let predictor=TouchPredictor(),mode=InputMode(language:.english),keys=LayoutCatalog.rows(for:mode).flatMap{$0}
        for prefix in ["𠄬",String(repeating:"x",count:10000),"👨‍👩‍👧‍👦",""] {
            let weights=predictor.weights(mode:mode,prefix:prefix,keys:keys)
            XCTAssertFalse(weights.isEmpty)
            XCTAssertTrue(weights.values.allSatisfy{$0.isFinite && $0>0})
        }
    }

    func testPredictionDoesNotMutateNativeCompositionOrCandidatePagination() {
        let predictor=TouchPredictor()
        for (language,input) in [(InputLanguage.korean,"ㄷㅐㅎ"),(.japanese,"nih"),(.pinyin,"taxih"),(.zhuyin,"ㄓ"),(.english,"hel"),(.vietnamese,"ma")] {
            let engine=NativeEngineTests().engine(language);engine.append(input)
            let before=(engine.raw,engine.composition,engine.candidates,engine.compositionCursorUTF16,engine.hasMoreCandidates)
            let weights=predictor.weights(mode:engine.mode,prefix:engine.touchPredictionPrefix,keys:LayoutCatalog.rows(for:engine.mode).flatMap{$0},candidates:engine.candidates)
            XCTAssertFalse(weights.isEmpty)
            XCTAssertEqual(engine.raw,before.0);XCTAssertEqual(engine.composition,before.1)
            XCTAssertEqual(engine.candidates,before.2);XCTAssertEqual(engine.compositionCursorUTF16,before.3)
            XCTAssertEqual(engine.hasMoreCandidates,before.4)
        }
    }

    func testRepeatedAllLanguagePredictionHasBoundedMemoryAndReusesSnapshot() {
        let predictor=TouchPredictor()
        let modes=InputLanguage.allCases.filter{$0 != .emoji}.map{InputMode(language:$0)}
        let keyboards=modes.map{LayoutCatalog.rows(for:$0).flatMap{$0}}
        var worst=0.0,cached=0.0
        func cycle(_ round:Int) {
            for (mode,keys) in zip(modes,keyboards) {
                let prefix=samples[mode.language]!+String(round%20)
                let start=Date.timeIntervalSinceReferenceDate
                let weights=predictor.weights(mode:mode,prefix:prefix,keys:keys)
                worst=max(worst,Date.timeIntervalSinceReferenceDate-start)
                let next=Date.timeIntervalSinceReferenceDate
                XCTAssertEqual(predictor.weights(mode:mode,prefix:prefix,keys:keys),weights)
                cached=max(cached,Date.timeIntervalSinceReferenceDate-next)
            }
        }
        func footprint()->UInt64 {
            var info=task_vm_info_data_t(),count=mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size/MemoryLayout<integer_t>.size)
            let status=withUnsafeMutablePointer(to:&info) { pointer in pointer.withMemoryRebound(to:integer_t.self,capacity:Int(count)) { task_info(mach_task_self_,task_flavor_t(TASK_VM_INFO),$0,&count) } }
            return status==KERN_SUCCESS ? info.phys_footprint:0
        }
        cycle(0);let baseline=footprint()
        for round in 1...40 { cycle(round) }
        let final=footprint()
        XCTAssertLessThan(final,baseline+12*1024*1024)
        print("Adaptive touch macOS: cold/warm worst=\(worst*1000) ms, cached worst=\(cached*1000) ms, footprint baseline=\(baseline), final=\(final)")
    }

    func testWorkerRunsOffMainThreadAndCoalescesRapidRequests() {
        let worker=TouchPredictionQueue(),mode=InputMode(language:.english),keys=LayoutCatalog.rows(for:mode).flatMap{$0}
        let entered=DispatchSemaphore(value:0),resume=DispatchSemaphore(value:0)
        let first=expectation(description:"In-flight request"),latest=expectation(description:"Latest request")
        worker.request(mode:mode,prefix:"h",keys:keys) { weights in
            XCTAssertFalse(Thread.isMainThread);XCTAssertFalse(weights.isEmpty)
            entered.signal()
            XCTAssertEqual(resume.wait(timeout:.now()+5),.success)
            first.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout:.now()+5),.success)
        for number in 1...100 {
            worker.request(mode:mode,prefix:"hello\(number)",keys:keys) { weights in
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertEqual(number,100,"Superseded queued requests must be discarded")
                XCTAssertFalse(weights.isEmpty);latest.fulfill()
            }
        }
        resume.signal();wait(for:[first,latest],timeout:5)
    }

    func testWorkerReleasesResourcesCancelsPendingWorkAndCanRestart() {
        let worker=TouchPredictionQueue(),mode=InputMode(language:.japanese),keys=LayoutCatalog.rows(for:mode).flatMap{$0}
        let entered=DispatchSemaphore(value:0),resume=DispatchSemaphore(value:0)
        let first=expectation(description:"In-flight request"),restarted=expectation(description:"Restarted request")
        worker.request(mode:mode,prefix:"に",keys:keys) { _ in
            entered.signal();XCTAssertEqual(resume.wait(timeout:.now()+5),.success);first.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout:.now()+5),.success)
        worker.request(mode:mode,prefix:"obsolete",keys:keys) { _ in XCTFail("Pending work was not cancelled") }
        worker.releaseResources();resume.signal();wait(for:[first],timeout:5)
        let reference=TouchPredictor().weights(mode:mode,prefix:"にh",keys:keys)
        worker.request(mode:mode,prefix:"にh",keys:keys) { weights in
            XCTAssertEqual(weights,reference);restarted.fulfill()
        }
        wait(for:[restarted],timeout:5)
    }
}
