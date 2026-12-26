import AppKit

/// A coloured surround for a screenshot that goes into a document or a post.
public struct CaptureBackdrop:Codable,Equatable,Sendable {
    public enum Fill:String,Codable,CaseIterable,Sendable { case white,gray,dark,sea,dusk,leaf,sand
        /// Top left to bottom right; the same colour twice is a plain fill.
        public var colors:(NSColor,NSColor) {
            func rgb(_ value:Int) -> NSColor { NSColor(deviceRed:CGFloat(value >> 16 & 255)/255,green:CGFloat(value >> 8 & 255)/255,blue:CGFloat(value & 255)/255,alpha:1) }
            switch self {
            case .white:return (rgb(0xFFFFFF),rgb(0xFFFFFF))
            case .gray:return (rgb(0xE9EBEE),rgb(0xE9EBEE))
            case .dark:return (rgb(0x23262B),rgb(0x23262B))
            case .sea:return (rgb(0x7CC4E8),rgb(0x2F6FB5))
            case .dusk:return (rgb(0xF3A58B),rgb(0x8A5A9E))
            case .leaf:return (rgb(0xB5DBA0),rgb(0x3F8F7B))
            case .sand:return (rgb(0xF6E3BF),rgb(0xDDA56E))
            }
        }
    }
    public enum Margin:String,Codable,CaseIterable,Sendable { case small,medium,large
        var share:Double { switch self { case .small:return 0.05;case .medium:return 0.09;case .large:return 0.15 } }
    }
    public var fill:Fill
    public var margin:Margin
    public var rounded:Bool
    public var shadow:Bool
    public init(fill:Fill = .sea,margin:Margin = .medium,rounded:Bool = true,shadow:Bool = true) { self.fill=fill;self.margin=margin;self.rounded=rounded;self.shadow=shadow }

    /// The same on all four sides. Based on the area, so neither a thin strip nor a long capture gets an odd one.
    func inset(for size:CGSize) -> Int { max(8,Int((sqrt(size.width*size.height)*margin.share).rounded())) }

    func rendered(_ image:CGImage,scale:CGFloat) throws -> CGImage {
        let inset=inset(for:CGSize(width:image.width,height:image.height)),width=image.width+inset*2,height=image.height+inset*2
        guard width <= 80_000_000/height else { throw CaptureImageExportFailure.pixelLimit }
        let space=CGColorSpaceCreateDeviceRGB(),colors=fill.colors
        guard let ctx=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue),
              let gradient=CGGradient(colorsSpace:space,colors:[colors.0.cgColor,colors.1.cgColor] as CFArray,locations:[0,1]) else { throw CaptureFailure.invalidImage }
        ctx.drawLinearGradient(gradient,start:CGPoint(x:0,y:height),end:CGPoint(x:width,y:0),options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
        let frame=CGRect(x:inset,y:inset,width:image.width,height:image.height)
        let radius=rounded ? min(10*scale,min(frame.width,frame.height)/4) : 0
        ctx.saveGState()
        if shadow { ctx.setShadow(offset:CGSize(width:0,height:-CGFloat(inset)*0.12),blur:CGFloat(inset)*0.5,color:NSColor.black.withAlphaComponent(0.38).cgColor) }
        // The picture and its shadow are drawn as one, so see-through parts of a window capture stay see-through.
        ctx.beginTransparencyLayer(auxiliaryInfo:nil)
        if radius > 0 { ctx.addPath(CGPath(roundedRect:frame,cornerWidth:radius,cornerHeight:radius,transform:nil));ctx.clip() }
        ctx.draw(image,in:frame)
        ctx.endTransparencyLayer();ctx.restoreGState()
        guard let output=ctx.makeImage() else { throw CaptureFailure.invalidImage }
        return output
    }
}
