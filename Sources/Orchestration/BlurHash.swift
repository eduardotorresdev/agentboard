import CoreGraphics
import Foundation

/// Wolt's BlurHash (https://blurha.sh): a picture's blur in a short string, shown on its card
/// before any pixel of it arrives.
public enum BlurHash {
    private static let digits = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#$%*+,-.:;=?@[]^_{|}~")

    /// The hash of `image` with `x` by `y` components (1...9 each), from a small copy of it.
    public static func encode(_ image: CGImage, x: Int = 4, y: Int = 3) -> String? {
        let width = 32, height = max(1, 32 * image.height / max(image.width, 1))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return encode(pixels: pixels, width: width, height: height, x: x, y: y)
    }

    /// The hash of RGBA bytes, `width` by `height`.
    public static func encode(pixels: [UInt8], width: Int, height: Int, x: Int, y: Int) -> String? {
        guard (1...9).contains(x), (1...9).contains(y), pixels.count >= width * height * 4 else { return nil }
        var factors: [(Double, Double, Double)] = []
        for j in 0..<y {
            for i in 0..<x {
                let scale = (i == 0 && j == 0) ? 1.0 : 2.0
                var r = 0.0, g = 0.0, b = 0.0
                for py in 0..<height {
                    for px in 0..<width {
                        let basis = cos(.pi * Double(i * px) / Double(width)) * cos(.pi * Double(j * py) / Double(height))
                        let at = (py * width + px) * 4
                        r += basis * linear(pixels[at]); g += basis * linear(pixels[at + 1]); b += basis * linear(pixels[at + 2])
                    }
                }
                let n = scale / Double(width * height)
                factors.append((r * n, g * n, b * n))
            }
        }
        var hash = base83((x - 1) + (y - 1) * 9, 1)
        let ac = factors.dropFirst()
        let maximum = ac.map { max(abs($0.0), abs($0.1), abs($0.2)) }.max() ?? 0
        let quantised = ac.isEmpty ? 0 : max(0, min(82, Int(floor(maximum * 166 - 0.5))))
        let maximumValue = ac.isEmpty ? 1 : Double(quantised + 1) / 166
        hash += base83(quantised, 1)
        let dc = factors[0]
        hash += base83((Int(srgb(dc.0)) << 16) + (Int(srgb(dc.1)) << 8) + Int(srgb(dc.2)), 4)
        for factor in ac {
            let q = { (value: Double) in max(0, min(18, Int(floor(signPow(value / maximumValue, 0.5) * 9 + 9.5))))}
            hash += base83(q(factor.0) * 19 * 19 + q(factor.1) * 19 + q(factor.2), 2)
        }
        return hash
    }

    /// The blur `hash` stands for, `width` by `height` pixels; nil for a string that isn't one.
    public static func decode(_ hash: String, width: Int = 32, height: Int = 32) -> CGImage? {
        let characters = Array(hash)
        guard characters.count >= 6, let size = value(characters[0..<1]) else { return nil }
        let x = size % 9 + 1, y = size / 9 + 1
        guard characters.count == 4 + 2 * x * y, let quantised = value(characters[1..<2]), let dc = value(characters[2..<6]) else { return nil }
        let maximum = Double(quantised + 1) / 166
        var colors = [(linear(UInt8(dc >> 16 & 255)), linear(UInt8(dc >> 8 & 255)), linear(UInt8(dc & 255)))]
        for index in 1..<(x * y) {
            guard let v = value(characters[(4 + index * 2)..<(6 + index * 2)]) else { return nil }
            let unq = { (q: Int) in signPow(Double(q - 9) / 9, 2) * maximum }
            colors.append((unq(v / 361), unq(v / 19 % 19), unq(v % 19)))
        }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for py in 0..<height {
            for px in 0..<width {
                var r = 0.0, g = 0.0, b = 0.0
                for j in 0..<y {
                    for i in 0..<x {
                        let basis = cos(.pi * Double(px * i) / Double(width)) * cos(.pi * Double(py * j) / Double(height))
                        let color = colors[i + j * x]
                        r += color.0 * basis; g += color.1 * basis; b += color.2 * basis
                    }
                }
                let at = (py * width + px) * 4
                pixels[at] = srgb(r); pixels[at + 1] = srgb(g); pixels[at + 2] = srgb(b)
            }
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func base83(_ value: Int, _ length: Int) -> String {
        String((1...length).map { digits[(value / Int(pow(83, Double(length - $0)))) % 83] })
    }

    private static func value(_ characters: ArraySlice<Character>) -> Int? {
        var result = 0
        for character in characters {
            guard let digit = digits.firstIndex(of: character) else { return nil }
            result = result * 83 + digit
        }
        return result
    }

    private static func linear(_ value: UInt8) -> Double {
        let v = Double(value) / 255
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    private static func srgb(_ value: Double) -> UInt8 {
        let v = max(0, min(1, value))
        return UInt8((v <= 0.0031308 ? v * 12.92 * 255 + 0.5 : (1.055 * pow(v, 1 / 2.4) - 0.055) * 255 + 0.5).rounded(.down))
    }

    private static func signPow(_ value: Double, _ exponent: Double) -> Double {
        copysign(pow(abs(value), exponent), value)
    }
}
