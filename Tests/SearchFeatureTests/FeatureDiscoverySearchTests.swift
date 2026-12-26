import Foundation
import NativeFeatureAPI
import SearchCore
import XCTest
@testable import SearchFeature

@MainActor private final class SearchDiscoveryProbe:FeatureDiscoveryAccess {
    let item=FeatureDiscoveryItem(id:"com.example.capture",name:"Recording",summary:"Record the screen",symbol:"viewfinder",storage:"Built in",permissions:["Screen Recording"])
    var enabled=false,enableCalls=0,recommendationsEnabled=false
    var places:[FeaturePageItem]=[],opened:[String]=[]
    func pages()->[FeaturePageItem]{places}
    func open(page id:String)->Bool{opened.append(id);return places.contains{$0.id==id}}
    func matches(_ query:String)->[FeatureDiscoveryItem]{query=="record" && !enabled ? [item]:[]}
    func enable(_ reviewed:FeatureDiscoveryItem)throws{XCTAssertEqual(reviewed,item);enabled=true;enableCalls+=1}
    func claimRecommendation(_ id:String)->FeatureDiscoveryItem?{nil}
}
@MainActor final class FeatureDiscoverySearchTests:XCTestCase {
    func testKeyboardSelectionReviewsBeforeEnablingAndCancelDoesNotEnable() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("thermo-owned-discovery-search-"+UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:root)}
        let service=SearchDiscoveryProbe(),model=LocalSearchModel(directory:root,executeQuery:{term,_,_,_ in .init(query:term,items:[])})
        model.discovery=service;model.query="record"
        for _ in 0..<100 where model.searching {try await Task.sleep(nanoseconds:10_000_000)}
        XCTAssertEqual(model.featureChoices,[service.item]);XCTAssertEqual(service.enableCalls,0)
        model.openSelected()
        XCTAssertEqual(model.featureReview,service.item);XCTAssertTrue(model.presentingDialog)
        model.cancelFeatureReview();XCTAssertEqual(service.enableCalls,0);XCTAssertFalse(model.presentingDialog)
        model.openSelected();model.enableReviewedFeature()
        XCTAssertEqual(service.enableCalls,1);XCTAssertTrue(model.featureChoices.isEmpty);XCTAssertNil(model.featureReview)
        model.stop();await model.finishStopping()
    }
    func testAThermoPageIsFoundByItsWordsAndOpenedOnlyWhenChosen() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("thermo-owned-discovery-search-"+UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:root)}
        let app=SearchItem(path:"/Applications/Chrome.app",name:"Chrome",kind:.application)
        let service=SearchDiscoveryProbe(),model=LocalSearchModel(directory:root,executeQuery:{term,_,_,_ in .init(query:term,items:term=="chrome" ? [app]:[])})
        model.discovery=service;model.listWindows={_ in []};model.listBookmarks={[]};model.listShortcuts={[]}
        service.places=[.init(id:"disk:overview",title:"空间去向",symbol:"chart.pie",words:["System Data","系统数据"]),.init(id:"tabs:home",title:"标签整理",symbol:"rectangle.stack",words:["Chrome"])]
        model.refreshWindows()
        func search(_ query:String) async throws {
            model.query=query
            for _ in 0..<100 where model.searching {try await Task.sleep(nanoseconds:10_000_000)}
        }
        for query in ["系统数据","xitongshuju","system data","空间去向"] {
            try await search(query);XCTAssertEqual(model.commands.map(\.action),[.page("disk:overview")],query)
        }
        XCTAssertEqual(service.opened,[]);model.run(try XCTUnwrap(model.commands.first));XCTAssertEqual(service.opened,["disk:overview"]);XCTAssertNil(model.error)
        try await search("chrome");XCTAssertEqual(model.selection,app.id);XCTAssertEqual(model.commands.map(\.action),[.page("tabs:home")])
        service.places=[];model.run(try XCTUnwrap(model.commands.first));XCTAssertNotNil(model.error)
        model.forgetWindows();try await search("系统数据");XCTAssertTrue(model.commands.isEmpty)
        model.stop();await model.finishStopping()
    }
    func testWhatWasTypedOpensBeforeAFeatureIsOffered() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("thermo-owned-discovery-search-"+UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:root)}
        let items=(1...6).map{SearchItem(path:"/Applications/Recorder \($0).app",name:"Recorder \($0)",kind:.application)}
        let service=SearchDiscoveryProbe(),model=LocalSearchModel(directory:root,executeQuery:{term,_,_,_ in .init(query:term,items:items)})
        model.discovery=service;model.query="record"
        for _ in 0..<100 where model.searching {try await Task.sleep(nanoseconds:10_000_000)}
        XCTAssertEqual(model.featureChoices,[service.item])
        XCTAssertEqual(model.selection,items[0].id)
        XCTAssertEqual(model.leadingItems.count,4);XCTAssertEqual(model.trailingItems.count,2)
        for _ in 0..<4 {model.move(1)}
        XCTAssertEqual(model.selection,"feature:"+service.item.id)
        model.move(1);XCTAssertEqual(model.selection,items[4].id)
        model.stop();await model.finishStopping()
    }
}
