import CoreGraphics
import Foundation
import ImageIO

// Redraw the three-terminal iDrug brand mark on an Apple HIG midnight-sapphire canvas
// with luminous Apple system cyan-to-blue glass refraction tones.
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(
    data: nil,
    width: 1024,
    height: 1024,
    bitsPerComponent: 8,
    bytesPerRow: 4096,
    space: rgb,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
)!

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
    CGColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
}

ctx.translateBy(x: 0, y: 1024)
ctx.scaleBy(x: 1, y: -1)

func fill(_ colors: [CGColor]) {
    let gradient = CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: 240, y: 0),
        end: CGPoint(x: 780, y: 1024),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
}

fill([color(12, 34, 78), color(8, 20, 48), color(4, 10, 26)])

ctx.saveGState()
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.setLineWidth(46)

func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

ctx.move(to: point(512, 857))
ctx.addCurve(to: point(410, 703), control1: point(452, 811), control2: point(409, 766))
ctx.addCurve(to: point(142, 422), control1: point(242, 700), control2: point(151, 602))
ctx.addCurve(to: point(370, 394), control1: point(233, 360), control2: point(305, 359))
ctx.addCurve(to: point(512, 144), control1: point(336, 285), control2: point(439, 183))
ctx.addCurve(to: point(654, 394), control1: point(585, 183), control2: point(688, 285))
ctx.addCurve(to: point(882, 422), control1: point(719, 359), control2: point(791, 360))
ctx.addCurve(to: point(614, 703), control1: point(873, 602), control2: point(782, 700))
ctx.addCurve(to: point(512, 857), control1: point(615, 766), control2: point(572, 811))
ctx.closePath()

for (x, y, r) in [(512, 321, 42), (512, 599, 68), (286, 506, 40), (738, 506, 40)] {
    ctx.addEllipse(in: CGRect(x: CGFloat(x - r), y: CGFloat(y - r), width: CGFloat(r * 2), height: CGFloat(r * 2)))
}
for (a, b) in [
    (point(512, 363), point(512, 531)),
    (point(512, 667), point(512, 835)),
    (point(319, 529), point(447, 600)),
    (point(705, 529), point(577, 600))
] {
    ctx.move(to: a)
    ctx.addLine(to: b)
}
ctx.replacePathWithStrokedPath()
ctx.clip()
fill([color(120, 232, 255), color(10, 132, 255), color(48, 209, 168)])
ctx.restoreGState()

let path = URL(fileURLWithPath: "App/Assets.xcassets/AppIcon.appiconset/Icon.png")
let dest = CGImageDestinationCreateWithURL(path as CFURL, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
precondition(CGImageDestinationFinalize(dest))
