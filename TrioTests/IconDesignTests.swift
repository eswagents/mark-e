import Testing
@testable import Trio

@Suite("App icon designs") struct IconDesignTests {
    @Test("The picker shows every icon once: no two of a design share a style") func everyIconOnce() {
        let listed = IconDesign.pickerDesigns.flatMap(\.icons)
        #expect(IconDesign.pickerDesigns == [.markE])
        #expect(listed == [.westGlass, .westCarbonSilver, .westMidnightIceBlue, .westForestMint, .westCreamGold])
    }

    @Test("The picker names mark-e and excludes legacy icon designs") func markEDesign() {
        #expect(IconDesign.markE.name == "mark-e")
        #expect(Icon_.westGlass.design == .markE)
        #expect(Icon_.trioBlack.design != .markE)
    }

    @Test("mark-e keeps its Liquid Glass default and offers four color schemes") func markEColorSchemes() {
        #expect(IconDesign.markE.icons == [
            .westGlass,
            .westCarbonSilver,
            .westMidnightIceBlue,
            .westForestMint,
            .westCreamGold
        ])
        #expect(IconDesign.markE.icon(preferring: .liquidGlass) == .westGlass)
        #expect(IconDesign.markE.icon(preferring: .carbonSilver) == .westCarbonSilver)
        #expect(IconDesign.markE.icon(preferring: .midnightIceBlue) == .westMidnightIceBlue)
        #expect(IconDesign.markE.icon(preferring: .forestMint) == .westForestMint)
        #expect(IconDesign.markE.icon(preferring: .creamGold) == .westCreamGold)
    }
}
