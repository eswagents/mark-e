import Testing
@testable import Trio

@Suite("App icon designs") struct IconDesignTests {
    @Test("The picker shows every icon once: no two of a design share a style") func everyIconOnce() {
        let listed = IconDesign.allCases.flatMap(\.icons)
        #expect(listed.count == Icon_.allCases.count)
        #expect(Set(listed) == Set(Icon_.allCases))
    }

    @Test("A style a design doesn't have shows the design's first icon") func missingStyle() {
        #expect(IconDesign.catWithPod.icon(preferring: .color) == .catWithPod)
        #expect(IconDesign.catWithPod.icon(preferring: .dark) == .catWithPodWhite)
        #expect(IconDesign.diabeetus.icon(preferring: .liquidGlass) == .wilford)
        #expect(IconDesign.west.icon(preferring: .liquidGlass) == .westGlass)
        #expect(IconDesign.west.icon(preferring: .dark) == .westGlass)
    }

    @Test("West keeps its Liquid Glass default and offers four color schemes") func westColorSchemes() {
        #expect(IconDesign.west.icons == [
            .westGlass,
            .westCarbonSilver,
            .westMidnightIceBlue,
            .westForestMint,
            .westCreamGold
        ])
        #expect(IconDesign.west.icon(preferring: .liquidGlass) == .westGlass)
        #expect(IconDesign.west.icon(preferring: .carbonSilver) == .westCarbonSilver)
        #expect(IconDesign.west.icon(preferring: .midnightIceBlue) == .westMidnightIceBlue)
        #expect(IconDesign.west.icon(preferring: .forestMint) == .westForestMint)
        #expect(IconDesign.west.icon(preferring: .creamGold) == .westCreamGold)
    }
}
