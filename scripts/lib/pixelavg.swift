import AppKit

// Average color of a PNG (a `screencapture -R` crop), printed as `rrggbb` in sRGB.
let args = CommandLine.arguments
guard args.count == 2, let image = NSImage(contentsOfFile: args[1]),
      let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else {
    FileHandle.standardError.write(Data("usage: pixelavg <png>\n".utf8))
    exit(2)
}
var red = 0.0, green = 0.0, blue = 0.0, count = 0.0
for y in 0..<rep.pixelsHigh {
    for x in 0..<rep.pixelsWide {
        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
        red += c.redComponent; green += c.greenComponent; blue += c.blueComponent; count += 1
    }
}
print(String(format: "%02x%02x%02x", Int((red / count * 255).rounded()),
             Int((green / count * 255).rounded()), Int((blue / count * 255).rounded())))
