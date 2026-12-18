import SwiftUI

struct StickerArtwork: View {
    let design: StickerDesign
    let photo: CGImage?
    var drag: CGSize = .zero
    var pinch: CGFloat = 1
    private var title: String { design.caption.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasCaption: Bool { design.edge != .none && !title.isEmpty }
    private let ink = Color(red: 0.19, green: 0.12, blue: 0.17)

    var body: some View {
        ZStack {
            design.paper.paint
            if let photo {
                let source = CGSize(width: photo.width, height: photo.height)
                let frame = design.crop(source, drag: drag, pinch: pinch)
                Image(decorative: photo, scale: 1).resizable().interpolation(.high)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
            } else {
                if design.paper != .clear {
                    Circle().fill(.white.opacity(0.2)).frame(width: 320).offset(x: -68, y: -86)
                    Circle().fill(.white.opacity(0.19)).frame(width: 190).offset(x: 142, y: 122)
                }
                DumplingDrawing(mood: design.mood)
                    .scaleEffect(hasCaption ? 0.9 : 1)
                    .offset(y: !hasCaption ? 0 : (design.edge == .top ? 35 : -34))
            }
            if hasCaption {
                VStack(spacing: 0) {
                    if design.edge == .bottom { Spacer() }
                    Text(title)
                        .font(.system(size: design.size, weight: .black, design: .rounded))
                        .lineLimit(2).minimumScaleFactor(0.4).multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 15).padding(.vertical, 5)
                        .frame(maxWidth: 298, maxHeight: 76)
                        .fixedSize(horizontal: false, vertical: true)
                        .background(ink.opacity(0.91), in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                        .padding(.horizontal, 11)
                    if design.edge == .top { Spacer() }
                }.padding(.vertical, 12)
            }
        }
        .frame(width: StickerDesign.side, height: StickerDesign.side)
        .clipped()
        .environment(\.colorScheme, .light)
        .environment(\.layoutDirection, .leftToRight)
    }
}

// The same vector paths supply the editor, mood thumbnails and exported PNG.
struct DumplingDrawing: View {
    let mood: StickerMood
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 320, y: size.height / 320)
            let ink = Color(red: 0.24, green: 0.13, blue: 0.17)
            let milk = Color(red: 1, green: 0.985, blue: 0.92)
            let honey = Color(red: 1, green: 0.72, blue: 0.29)
            let pink = Color(red: 1, green: 0.47, blue: 0.47)
            func draw(_ path: Path, _ color: Color? = nil, width: CGFloat = 6) {
                if let color { context.fill(path, with: .color(color)) }
                if width > 0 { context.stroke(path, with: .color(ink), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)) }
            }
            func oval(_ x: CGFloat, _ y: CGFloat, _ rx: CGFloat, _ ry: CGFloat, _ color: Color, _ width: CGFloat = 0) {
                draw(Path(ellipseIn: CGRect(x: x-rx, y: y-ry, width: rx*2, height: ry*2)), color, width: width)
            }
            func arc(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, _ width: CGFloat = 6) {
                var p = Path(); p.move(to: a); p.addQuadCurve(to: b, control: c); draw(p, width: width)
            }
            func glint(_ x: CGFloat, _ y: CGFloat, _ scale: CGFloat) {
                var p = Path()
                for (i, pt) in [(0.0,-18.0),(4,-5),(14,0),(4,5),(0,18),(-4,5),(-14,0),(-4,-5)].enumerated() {
                    let point = CGPoint(x: x + scale*pt.0, y: y + scale*pt.1)
                    if i == 0 { p.move(to: point) } else { p.addLine(to: point) }
                }
                p.closeSubpath()
                draw(p, honey, width: 3)
            }

            oval(160, 255, 106, 14, ink.opacity(0.12))
            var head = Path()
            head.move(to: .init(x: 48, y: 166))
            head.addQuadCurve(to: .init(x: 70, y: 116), control: .init(x: 50, y: 133))
            head.addQuadCurve(to: .init(x: 81, y: 59), control: .init(x: 62, y: 61))
            head.addQuadCurve(to: .init(x: 131, y: 89), control: .init(x: 99, y: 52))
            head.addQuadCurve(to: .init(x: 189, y: 89), control: .init(x: 160, y: 83))
            head.addQuadCurve(to: .init(x: 239, y: 59), control: .init(x: 221, y: 52))
            head.addQuadCurve(to: .init(x: 250, y: 116), control: .init(x: 258, y: 61))
            head.addQuadCurve(to: .init(x: 272, y: 166), control: .init(x: 270, y: 133))
            head.addCurve(to: .init(x: 160, y: 252), control1: .init(x: 287, y: 231), control2: .init(x: 232, y: 252))
            head.addCurve(to: .init(x: 48, y: 166), control1: .init(x: 88, y: 252), control2: .init(x: 33, y: 231))
            draw(head, milk, width: 7)
            for side: CGFloat in [-1, 1] {
                let x = 160 + side*49
                var ear = Path()
                ear.move(to: .init(x: 160 + side*51, y: 93))
                ear.addQuadCurve(to: .init(x: 160 + side*72, y: 106), control: .init(x: 160 + side*83, y: 54))
                ear.closeSubpath()
                draw(ear, pink.opacity(0.7), width: 0)
                oval(160 + side*76, 188, 17, 10, pink.opacity(mood == .angry ? 0.83 : 0.51))
                switch mood {
                case .happy:
                    arc(.init(x: x-14, y: 164), .init(x: x, y: 134), .init(x: x+14, y: 164), 8)
                case .tired:
                    arc(.init(x: x-16, y: 166), .init(x: x, y: 174), .init(x: x+16, y: 166), 7)
                case .surprise:
                    oval(x, 157, 21, 25, ink)
                    oval(x-6, 148, 7.5, 8, .white)
                    oval(x+8, 167, 3, 3, .white)
                case .angry:
                    oval(x, 169, 7, 12, ink)
                    arc(.init(x: x-side*14, y: 151), .init(x: x, y: 148), .init(x: x+side*19, y: 136), 8)
                }
            }
            switch mood {
            case .happy:
                var mouth = Path()
                mouth.move(to: .init(x: 139, y: 178)); mouth.addLine(to: .init(x: 181, y: 178))
                mouth.addQuadCurve(to: .init(x: 139, y: 178), control: .init(x: 160, y: 238))
                draw(mouth, pink)
                glint(37, 93, 1.15); glint(279, 129, 0.8)
            case .surprise:
                oval(160, 202, 12, 16, pink, 5)
                glint(278, 75, 1.25); glint(27, 164, 0.8)
            case .angry:
                arc(.init(x: 143, y: 196), .init(x: 160, y: 177), .init(x: 177, y: 196), 7)
                arc(.init(x: 151, y: 61), .init(x: 157, y: 51), .init(x: 160, y: 42), 5)
                arc(.init(x: 164, y: 63), .init(x: 174, y: 58), .init(x: 179, y: 52), 5)
            case .tired:
                oval(160, 204, 10, 12, pink, 5)
                oval(176, 194, 12, 16, Color.cyan.opacity(0.3), 3)
                context.draw(Text("z Z").font(.system(size: 29, weight: .black, design: .rounded)).foregroundStyle(ink), at: .init(x: 280, y: 64))
            }
            for x: CGFloat in [95, 225] {
                oval(x, 238, 30, 19, milk, 6)
                for offset: CGFloat in [-6, 6] {
                    arc(.init(x: x+offset, y: 245), .init(x: x+offset, y: 248), .init(x: x+offset, y: 253), 3)
                }
            }
        }
        .accessibilityLabel(mood.rawValue)
    }
}
