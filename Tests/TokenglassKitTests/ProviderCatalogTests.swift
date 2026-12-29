import Testing
@testable import TokenglassKit

@Suite struct ProviderCatalogTests {
    @Test(arguments: ProviderID.allCases)
    func registeredProvider(_ id: ProviderID) {
        let descriptor = id.descriptor
        #expect(descriptor.id == id)
        #expect(descriptor.makeProvider().id == id)
        #expect(ProviderID(probeName: id.rawValue) == id)
        for alias in descriptor.aliases {
            #expect(ProviderID(probeName: alias) == id)
        }
    }

    @Test func probeNamesAreIndependentOfSavedIDs() {
        #expect(ProviderID(probeName: "agy") == .antigravity)
        #expect(ProviderID(probeName: "opencode") == .openCode)
        #expect(ProviderID.openCode.rawValue == "openCode")
        #expect(ProviderID(probeName: "unknown") == nil)
    }
}
