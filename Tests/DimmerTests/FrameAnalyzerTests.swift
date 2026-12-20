import CoreVideo
import Foundation
import Testing
@testable import Dimmer

@Suite
struct FrameAnalyzerTests {
    private let analyzer = FrameAnalyzer(darkPixelThreshold: 0.15, brightPixelThreshold: 0.85)

    @Test
    func calculatesDistributionStatisticsFromLinearLuminance() throws {
        let analysis = try #require(analyzer.analyze(
            luminances: [0, 0.25, 0.50, 0.75, 1],
            width: 5,
            height: 1
        ))
        let statistics = analysis.statistics

        #expect(analysis.sampledPixelCount == 5)
        #expect(abs(statistics.meanLuminance - 0.50) < 0.000_001)
        #expect(abs(statistics.medianLuminance - 0.50) < 0.000_001)
        #expect(abs(statistics.p90Luminance - 0.90) < 0.000_001)
        #expect(abs(statistics.p95Luminance - 0.95) < 0.000_001)
        #expect(abs(statistics.p99Luminance - 0.99) < 0.000_001)
        #expect(abs(statistics.darkPixelFraction - 0.20) < 0.000_001)
        #expect(abs(statistics.brightPixelFraction - 0.20) < 0.000_001)
    }

    @Test
    func highlightFractionDoesNotDominateRobustContentScore() throws {
        var darkWithOneHighlight = Array(repeating: 0.02, count: 999)
        darkWithOneHighlight.append(1)
        let mostlyDark = try #require(analyzer.analyze(
            luminances: darkWithOneHighlight,
            width: 100,
            height: 10
        ))
        let bright = try #require(analyzer.analyze(
            luminances: Array(repeating: 0.95, count: 1_000),
            width: 100,
            height: 10
        ))

        #expect(mostlyDark.statistics.contentBrightnessScore() < 0.08)
        #expect(bright.statistics.contentBrightnessScore() > 0.85)
        #expect(mostlyDark.statistics.maximumLuminance == 1)
    }

    @Test
    func rejectsInvalidDimensionsAndNormalizesInputValues() {
        #expect(analyzer.analyze(luminances: [0.5], width: 0, height: 1) == nil)

        let analysis = analyzer.analyze(luminances: [-1, 2], width: 2, height: 1)
        #expect(analysis?.statistics.minimumLuminance == 0)
        #expect(analysis?.statistics.maximumLuminance == 1)
    }

    @Test
    func pixelBufferChannelsAreReadInBGRAOrder() throws {
        let blue = try analyzeUniformPixels(blue: 255, green: 0, red: 0)
        let green = try analyzeUniformPixels(blue: 0, green: 255, red: 0)
        let red = try analyzeUniformPixels(blue: 0, green: 0, red: 255)

        #expect(abs(blue.statistics.meanLuminance - 0.0722) < 0.000_001)
        #expect(abs(green.statistics.meanLuminance - 0.7152) < 0.000_001)
        #expect(abs(red.statistics.meanLuminance - 0.2126) < 0.000_001)
    }

    @Test
    func pixelBufferValuesAreDecodedFromSRGBBeforeWeighting() throws {
        let gray = try analyzeUniformPixels(blue: 128, green: 128, red: 128)
        let nearBlack = try analyzeUniformPixels(blue: 10, green: 10, red: 10)

        // 128 is on the power segment of the sRGB curve, 10 on the linear one.
        #expect(abs(gray.statistics.meanLuminance - pow(((128.0 / 255) + 0.055) / 1.055, 2.4)) < 0.000_001)
        #expect(abs(nearBlack.statistics.meanLuminance - ((10.0 / 255) / 12.92)) < 0.000_001)
    }

    @Test
    func pixelBufferRowPaddingIsNotSampled() throws {
        // Five BGRA pixels need 20 bytes; each row is padded with white to 64.
        let buffer = try makeBGRABuffer(width: 5, height: 3) { _, row in
            let level: UInt8 = row == 1 ? 128 : 0
            return (level, level, level)
        }
        try #require(CVPixelBufferGetBytesPerRow(buffer) > 5 * 4)
        let analysis = try #require(analyzer.analyze(pixelBuffer: buffer))
        let linearGray = pow(((128.0 / 255) + 0.055) / 1.055, 2.4)

        #expect(analysis.width == 5)
        #expect(analysis.height == 3)
        #expect(analysis.sampledPixelCount == 15)
        #expect(analysis.statistics.minimumLuminance == 0)
        #expect(abs(analysis.statistics.maximumLuminance - linearGray) < 0.000_001)
        #expect(abs(analysis.statistics.meanLuminance - (linearGray / 3)) < 0.000_001)
        #expect(analysis.statistics.brightPixelFraction == 0)
    }

    @Test
    func rejectsPixelBuffersThatAreNotBGRA() throws {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 4, 4, kCVPixelFormatType_32ARGB, nil, &buffer)
        try #require(status == kCVReturnSuccess)

        #expect(analyzer.analyze(pixelBuffer: try #require(buffer)) == nil)
    }

    @Test
    func pixelBufferMatchesReferenceConversionForEveryChannelValue() throws {
        var mismatches: [String] = []
        for value in UInt8.min...UInt8.max {
            let colors: [(blue: UInt8, green: UInt8, red: UInt8)] = [
                (value, 0, 0), (0, value, 0), (0, 0, value), (value, value, value)
            ]
            for color in colors {
                let buffer = try makeBGRABuffer(width: 1, height: 1) { _, _ in color }
                let expected = analyzer.analyze(luminances: [referenceLuminance(color)], width: 1, height: 1)
                if analyzer.analyze(pixelBuffer: buffer) != expected {
                    mismatches.append("\(color)")
                }
            }
        }

        #expect(mismatches.isEmpty)
    }

    @Test
    func srgbLookupTableIsBitIdenticalToPowConversion() throws {
        let table = FrameAnalyzer.srgbToLinearTable
        try #require(table.count == 256)

        let mismatches = (0...255).filter { table[$0].bitPattern != referenceLinear(UInt8($0)).bitPattern }
        #expect(mismatches.isEmpty)
    }

    private func analyzeUniformPixels(blue: UInt8, green: UInt8, red: UInt8) throws -> FrameAnalysis {
        let buffer = try makeBGRABuffer(width: 2, height: 2) { _, _ in (blue, green, red) }
        return try #require(analyzer.analyze(pixelBuffer: buffer))
    }

    /// Builds an opaque in-memory BGRA buffer. Row padding is filled with
    /// white, so sampling it would change the statistics.
    private func makeBGRABuffer(
        width: Int,
        height: Int,
        color: (_ column: Int, _ row: Int) -> (blue: UInt8, green: UInt8, red: UInt8)
    ) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferBytesPerRowAlignmentKey as String: 64] as CFDictionary
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer)
        try #require(status == kCVReturnSuccess)
        let pixelBuffer = try #require(buffer)

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = try #require(CVPixelBufferGetBaseAddress(pixelBuffer))
            .initializeMemory(as: UInt8.self, repeating: 255, count: bytesPerRow * height)
        for row in 0..<height {
            for column in 0..<width {
                let pixel = bytes + (row * bytesPerRow) + (column * 4)
                let value = color(column, row)
                pixel[0] = value.blue
                pixel[1] = value.green
                pixel[2] = value.red
                pixel[3] = 255
            }
        }
        return pixelBuffer
    }

    /// The conversion `FrameAnalyzer` documents, written out with `pow`:
    /// sRGB decode, then Rec. 709 weights in the analyzer's order.
    private func referenceLuminance(_ color: (blue: UInt8, green: UInt8, red: UInt8)) -> Double {
        (0.2126 * referenceLinear(color.red))
            + (0.7152 * referenceLinear(color.green))
            + (0.0722 * referenceLinear(color.blue))
    }

    private func referenceLinear(_ channel: UInt8) -> Double {
        let component = Double(channel) / 255
        return component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
    }
}
