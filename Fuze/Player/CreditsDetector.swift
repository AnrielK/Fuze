import CoreGraphics
import Vision

/// Rozpozná snímek se závěrečnými titulky: hodně řádků textu (jména, funkce),
/// případně méně textu na tmavém pozadí. Používá rozpoznávání textu z Vision
/// (model je součástí iOS, nic se nestahuje a vše běží v zařízení).
enum CreditsDetector {
    static func isCredits(_ image: CGImage) async -> Bool { await analyze(image).isCredits }

    /// Výsledek i s počtem řádků a jasem (pro diagnostiku).
    static func analyze(_ image: CGImage) async -> (isCredits: Bool, lines: Int, brightness: Double) {
        let lines = await textLines(in: image)
        let brightness = averageBrightness(image)
        return (lines >= 4 || (lines >= 2 && brightness < 0.12), lines, brightness)
    }

    /// Počet řádků textu (rychlé rozpoznání, bez jazykové opravy), mimo hlavní vlákno.
    private static func textLines(in image: CGImage) async -> Int {
        await Task.detached(priority: .utility) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .fast
            request.usesLanguageCorrection = false
            // Drobný text (jména v titulcích) má na snímku zmenšeném na šířku 1280 pár pixelů.
            request.minimumTextHeight = 0.012
            do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return 0 }
            return (request.results ?? []).filter { observation in
                guard let best = observation.topCandidates(1).first else { return false }
                return best.confidence > 0.3 && best.string.trimmingCharacters(in: .whitespaces).count >= 3
            }.count
        }.value
    }

    /// Průměrný jas 0–1 (snímek zmenšený na 16×16).
    private static func averageBrightness(_ image: CGImage) -> Double {
        let size = 16
        var pixels = [UInt8](repeating: 0, count: size * size)
        guard let context = CGContext(data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return 1 }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return Double(pixels.reduce(0) { $0 + Int($1) }) / Double(pixels.count * 255)
    }
}
