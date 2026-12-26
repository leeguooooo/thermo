import Foundation
import ModuleHost
import ModuleKit
import NativeFeatureAPI
import ThermoL10n
import XCTest
@testable import ThermoShell

@MainActor final class FeatureDiscoveryTests:ThermoCompositionTestCase {
    private func withService(_ body:(FeatureDiscoveryService,ModuleCenter,UserDefaults,()->Int)throws->Void) rethrows {
        let name="thermo-owned-discovery-"+UUID().uuidString,defaults=UserDefaults(suiteName:name)!
        defer{defaults.removePersistentDomain(forName:name)}
        defaults.set(false,forKey:ModuleCenter.key(BuiltinModuleManifests.capture.id))
        var starts=0
        let center=ModuleCenter(manager:ModuleManager(app:URL(fileURLWithPath:"/nonexistent/ThermoDiscovery.app")),defaults:defaults,startBuiltin:{_ in starts+=1})
        let service=FeatureDiscoveryService(center:center,defaults:defaults,catalog:ShellNativeCatalog.catalog)
        try body(service,center,defaults,{starts})
    }
    func testFeatureCenterMatchesAcrossLocalizedEntryAndModuleID() {
        let language = L10n.override
        L10n.override = .simplifiedChinese
        defer { L10n.override = language }
        let performance = BuiltinModuleManifests.performance
        let terms = FeatureCatalogSearch.terms("  PERFORMANCE   风扇 ")
        XCTAssertTrue(FeatureCatalogSearch.matches(performance, terms: terms, builtin: true))
        XCTAssertTrue(FeatureCatalogSearch.matches(performance, terms: FeatureCatalogSearch.terms("ＣＰＵ usage"), builtin: true))
        XCTAssertFalse(FeatureCatalogSearch.matches(BuiltinModuleManifests.capture, terms: terms, builtin: true))
        XCTAssertTrue(FeatureCatalogSearch.matches(performance, terms: [], builtin: true))
    }

    func testOnlyPagesOfSwitchedOnFeaturesAreOfferedToSearch() {
        withService { service, center, defaults, starts in
            defaults.set(true, forKey: ModuleCenter.key(BuiltinModuleManifests.disk.id))
            defaults.set(false, forKey: ModuleCenter.key(BuiltinModuleManifests.displays.id))
            let pages = service.pages(), ids = Set(pages.map(\.id))
            XCTAssertTrue(ids.contains(BuiltinModuleManifests.disk.id + ":overview"))
            XCTAssertTrue(pages.first { $0.id == BuiltinModuleManifests.disk.id + ":overview" }?.words.contains("系统数据") == true)
            XCTAssertFalse(ids.contains { $0.contains(BuiltinModuleManifests.displays.id) || $0.contains(BuiltinModuleManifests.search.id) || $0.contains(BuiltinModuleManifests.capture.id) })
            XCTAssertFalse(service.open(page: BuiltinModuleManifests.displays.id + ":home"))
            XCTAssertEqual(starts(), 0)
        }
    }

    func testFeatureCenterCanOpenTheMatchedChildPageWithoutAnExtraNavigationStep() {
        let language = L10n.override
        L10n.override = .simplifiedChinese
        defer { L10n.override = language }
        withService { _, center, defaults, starts in
            let id = BuiltinModuleManifests.space.id
            defaults.set(true, forKey: ModuleCenter.key(id))
            let pages = center.navigationPages.filter { $0.module.id == id }
            XCTAssertEqual(FeatureCatalogSearch.launchPages(pages, terms: []).map(\.entry.id), ["browse"])
            XCTAssertEqual(FeatureCatalogSearch.launchPages(pages, terms: FeatureCatalogSearch.terms("space 重复")).map(\.entry.id), ["duplicates"])
            XCTAssertEqual(starts(), 0)
        }
    }

    func testChineseRecordingIntentUsesMetadataAndRequiresReviewedEnable() throws {
        let language=L10n.override;L10n.override = .simplifiedChinese;defer{L10n.override=language}
        try withService{service,center,_,starts in
            let item=try XCTUnwrap(service.matches("录屏").first)
            XCTAssertEqual(item.id,BuiltinModuleManifests.capture.id)
            XCTAssertTrue(item.storage.contains("无需额外下载"))
            XCTAssertTrue(item.permissions.contains{$0.contains("屏幕录制")})
            XCTAssertEqual(starts(),0,"Searching metadata must not construct or start the disabled feature")
            XCTAssertFalse(center.isOn(item.id))
            try service.enable(item)
            XCTAssertTrue(center.isOn(item.id));XCTAssertEqual(starts(),1)
            try service.enable(item)
            XCTAssertEqual(starts(),1,"A repeated confirmation must not restart an already enabled feature")
            XCTAssertTrue(service.matches("录屏").isEmpty)
        }
    }
    func testSuggestionsIgnoreFragmentsAndModuleIDs() {
        let language=L10n.override;L10n.override = .english;defer{L10n.override=language}
        let layouts=BuiltinModuleManifests.windowLayouts
        func suggests(_ query:String)->Bool {FeatureCatalogSearch.suggests(layouts,terms:FeatureCatalogSearch.terms(query),builtin:true)}
        XCTAssertFalse(suggests("th"),"\"thirds\" in the summary must not answer the first letters of Thermo")
        XCTAssertFalse(suggests("thermo"));XCTAssertFalse(suggests("indow"));XCTAssertFalse(suggests(""))
        XCTAssertTrue(suggests("win"));XCTAssertTrue(suggests("window lay"));XCTAssertTrue(suggests("thirds"))
        L10n.override = .simplifiedChinese
        XCTAssertTrue(suggests("布局"))
    }
    func testChangedAccessDescriptionAndUnknownFeatureCannotBeEnabled() throws {
        let language=L10n.override;L10n.override = .english;defer{L10n.override=language}
        try withService{service,center,defaults,starts in
            let item=try XCTUnwrap(service.matches("recording").first)
            let changed=FeatureDiscoveryItem(id:item.id,name:item.name,summary:item.summary,symbol:item.symbol,storage:item.storage,permissions:[])
            XCTAssertThrowsError(try service.enable(changed))
            XCTAssertFalse(center.isOn(item.id));XCTAssertEqual(starts(),0)
            let unknown=FeatureDiscoveryItem(id:"com.example.unknown",name:"Unknown",summary:"",symbol:"",storage:"",permissions:[])
            XCTAssertThrowsError(try service.enable(unknown))
            XCTAssertNil(defaults.object(forKey:ModuleCenter.key(unknown.id)))
        }
    }
    func testRecommendationOptOutDoesNotConsumeAndSeenChoiceSurvivesServiceRecreation() {
        withService{service,center,defaults,starts in
            let id=BuiltinModuleManifests.capture.id
            service.recommendationsEnabled=false
            XCTAssertNil(service.claimRecommendation(id))
            service.recommendationsEnabled=true
            XCTAssertNotNil(service.claimRecommendation(id))
            XCTAssertNil(service.claimRecommendation(id))
            let next=FeatureDiscoveryService(center:center,defaults:defaults,catalog:ShellNativeCatalog.catalog)
            XCTAssertNil(next.claimRecommendation(id));XCTAssertEqual(starts(),0)
        }
    }
}
