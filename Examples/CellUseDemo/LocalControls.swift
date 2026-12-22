import Foundation
import CoreGraphics

// Sample only the control itself. A playing video changes the pixels around it.
struct LocalControls {
    enum Icon: Equatable { case heart, lens, send }
    let pixels: [UInt8]
    let width = 360
    let height: Int
    init?(_ image: CGImage) {
        let h = image.height * 360 / max(image.width,1)
        guard (400...1100).contains(h) else { return nil }
        var rgba = [UInt8](repeating:0,count:360*h*4)
        let ok = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let ctx = CGContext(data:bytes.baseAddress,width:360,height:h,bitsPerComponent:8,
                bytesPerRow:1440,space:CGColorSpaceCreateDeviceRGB(),
                bitmapInfo:CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image,in:CGRect(x:0,y:0,width:360,height:h))
            return true
        }
        guard ok else { return nil }
        height = h
        pixels = rgba
    }
    func find(_ icon: Icon) -> (x:Double,y:Double)? {
        let top = icon == .lens ? 0.055 : (icon == .send ? 0.32 : 0.24)
        let bottom = icon == .lens ? 0.16 : (icon == .send ? 0.99 : 0.79)
        let lo = Int(Double(height)*top), hi = Int(Double(height)*bottom)
        var mask = [UInt8](repeating:0,count:width*height)
        for y in lo..<hi {
            for x in 302..<width {
                let i = y*width+x, p = 4*i
                let r = Int(pixels[p]), g = Int(pixels[p+1]), b = Int(pixels[p+2])
                let color = icon == .send ? (b > 150 && b-r > 75 && b-g > 30) || (g > 130 && g-r > 60 && g-b > 30) : min(r,g,b) > 207
                if color { mask[i] = 1 }
            }
        }
        var hits: [(Double,Double)] = []
        for row in lo..<hi {
            for col in 302..<width where mask[row*width+col] == 1 {
                let start = row*width+col
                var stack = [start]
                mask[start] = 2
                var left = col, right = col, base = row, count = 0
                while let i = stack.popLast() {
                    let x = i%width, y = i/width
                    left = min(left,x); right = max(right,x); base = max(base,y); count += 1
                    for j in [i-1,i+1,i-width,i+width] where mask[j] == 1 {
                        mask[j] = 2
                        stack.append(j)
                    }
                }
                let w = right-left+1, h = base-row+1
                guard (14...41).contains(w), (14...41).contains(h), abs(w-h) <= 7 else { continue }
                let fill = Double(count)/Double(w*h)
                func ink(_ a:Double,_ b:Double) -> Bool {
                    mask[(row+Int(b*Double(h-1)))*width+left+Int(a*Double(w-1))] != 0
                }
                switch icon {
                case .heart:
                    guard w >= 21, (0.51...0.82).contains(fill), ink(0.25,0.16), ink(0.75,0.16),
                          !ink(0.5,0.03), ink(0.5,0.48), ink(0.5,0.85), !ink(0.14,0.82), !ink(0.86,0.82) else { continue }
                case .lens:
                    guard (0.14...0.52).contains(fill), !ink(0.4,0.4), ink(0.91,0.91),
                          !ink(0.1,0.9), !ink(0.9,0.1),
                          (0...3).contains(where:{ink(0.4,Double($0)*0.05)}),
                          (0...3).contains(where:{ink(Double($0)*0.05,0.4)}) else { continue }
                case .send:
                    guard w >= 21, abs(w-h) <= 3, (0.52...0.81).contains(fill),
                          ink(0.2,0.5), ink(0.8,0.5), !ink(0.5,0.42), !ink(0.5,0.65),
                          (0...4).contains(where:{!ink(0.37,0.33+Double($0)*0.04)}),
                          (0...4).contains(where:{!ink(0.63,0.33+Double($0)*0.04)}),
                          ink(0.5,0.1), ink(0.5,0.92), !ink(0.08,0.08), !ink(0.92,0.92) else { continue }
                }
                hits.append((Double(left+right+1)/720,Double(row+base+1)/Double(2*height)))
            }
        }
        return hits.count == 1 ? hits[0] : nil
    }
}
