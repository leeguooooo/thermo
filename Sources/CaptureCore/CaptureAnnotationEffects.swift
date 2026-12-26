import AppKit
import CoreImage
import Foundation

public struct CaptureAnnotationOptions:Codable,Sendable,Equatable {
    public var strength=12.0
    public var zoom=2.0
    public var opacity=0.6
    public var angle = -30.0
    public var ellipse=false
    public var arrowComment=""
    public var arrowStart:CaptureArrowHead = .none
    public var arrowEnd:CaptureArrowHead = .open
    public var lineStart:CaptureArrowHead = .none
    public var lineEnd:CaptureArrowHead = .none
    public var lineJoin:CaptureLineJoin = .round
    public var lineCap:CaptureLineCap = .round
    public var linePattern:CaptureLinePattern = .solid
    public var numberShape:CaptureNumberShape = .circle
    public var numberFilled=true
    public var numberLeader=false
    public var numberFormat:CaptureNumberFormat = .decimal
    public var numberValue:Int?
    public init() {}
    private enum CodingKeys:String,CodingKey {case strength,zoom,opacity,angle,ellipse,arrowComment,arrowStart,arrowEnd,lineStart,lineEnd,lineJoin,lineCap,linePattern,numberShape,numberFilled,numberLeader,numberFormat,numberValue}
    public init(from decoder:Decoder) throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        strength=try c.decodeIfPresent(Double.self,forKey:.strength) ?? 12
        zoom=try c.decodeIfPresent(Double.self,forKey:.zoom) ?? 2
        opacity=try c.decodeIfPresent(Double.self,forKey:.opacity) ?? 0.6
        angle=try c.decodeIfPresent(Double.self,forKey:.angle) ?? -30
        ellipse=try c.decodeIfPresent(Bool.self,forKey:.ellipse) ?? false
        arrowComment=try c.decodeIfPresent(String.self,forKey:.arrowComment) ?? ""
        arrowStart=try c.decodeIfPresent(CaptureArrowHead.self,forKey:.arrowStart) ?? .none
        arrowEnd=try c.decodeIfPresent(CaptureArrowHead.self,forKey:.arrowEnd) ?? .open
        lineStart=try c.decodeIfPresent(CaptureArrowHead.self,forKey:.lineStart) ?? .none
        lineEnd=try c.decodeIfPresent(CaptureArrowHead.self,forKey:.lineEnd) ?? .none
        lineJoin=try c.decodeIfPresent(CaptureLineJoin.self,forKey:.lineJoin) ?? .round
        lineCap=try c.decodeIfPresent(CaptureLineCap.self,forKey:.lineCap) ?? .round
        linePattern=try c.decodeIfPresent(CaptureLinePattern.self,forKey:.linePattern) ?? .solid
        numberShape=try c.decodeIfPresent(CaptureNumberShape.self,forKey:.numberShape) ?? .circle
        numberFilled=try c.decodeIfPresent(Bool.self,forKey:.numberFilled) ?? true
        numberLeader=try c.decodeIfPresent(Bool.self,forKey:.numberLeader) ?? false
        numberFormat=try c.decodeIfPresent(CaptureNumberFormat.self,forKey:.numberFormat) ?? .decimal
        numberValue=try c.decodeIfPresent(Int.self,forKey:.numberValue)
    }
    public var valid:Bool { arrowComment.count <= 2000 && strength.isFinite && (1...128).contains(strength) && zoom.isFinite && (1...8).contains(zoom) && opacity.isFinite && (0...1).contains(opacity) && angle.isFinite && (-180...180).contains(angle) && (numberValue == nil || (1...3999).contains(numberValue!)) }

}

extension CaptureDocument {
    /// One context for every blur: building it costs more than a small blur itself.
    private static let effectContext=CIContext(options:[.cacheIntermediates:false])
    static func effect(_ item:CaptureAnnotation,in ctx:CGContext,base:CGImage?) throws {
        guard let a=item.points.first,let b=item.points.last else { return }
        let raw=CGRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(a.x-b.x),height:abs(a.y-b.y))
        let transform=ctx.ctm
        guard abs(transform.determinant) > 0.000001 else { throw CaptureFailure.invalidImage }
        if item.tool == .spotlight {
            // Paints over the picture without reading it, so it can also be drawn straight into a window.
            ctx.saveGState();defer { ctx.restoreGState() }
            ctx.beginPath();ctx.addRect(ctx.boundingBoxOfClipPath)
            if item.options.ellipse { ctx.addEllipse(in:raw) } else { ctx.addRect(raw) }
            ctx.setFillColor(NSColor.black.withAlphaComponent(item.options.opacity).cgColor);ctx.drawPath(using:.eoFill)
            return
        }
        guard ctx.width > 0,ctx.height > 0 else { throw CaptureFailure.invalidImage }
        let bounds=CGRect(x:0,y:0,width:ctx.width,height:ctx.height)
        let rect=raw.applying(transform).standardized.intersection(bounds).integral
        let scale=max(abs(transform.a),abs(transform.d))
        // The pixels of one area. Taking `ctx.makeImage()` instead would make the next drawing copy the whole bitmap.
        func pixels(_ area:CGRect) throws -> CGImage {
            let top=Int(bounds.height-area.maxY),left=Int(area.minX)
            if let data=ctx.data,ctx.bitsPerPixel == 32,let space=ctx.colorSpace,
               let part=CGContext(data:data+top*ctx.bytesPerRow+left*4,width:Int(area.width),height:Int(area.height),bitsPerComponent:8,
                                  bytesPerRow:ctx.bytesPerRow,space:space,bitmapInfo:ctx.bitmapInfo.rawValue),
               let image=part.makeImage() { return image }
            guard let image=ctx.makeImage()?.cropping(to:CGRect(x:area.minX,y:bounds.height-area.maxY,width:area.width,height:area.height)) else { throw CaptureFailure.invalidImage }
            return image
        }
        ctx.saveGState();defer { ctx.restoreGState() }
        switch item.tool {
        case .eraser,.eraserRect:
            guard let base else { throw CaptureFailure.invalidImage }
            if item.tool == .eraserRect { ctx.clip(to:raw) }
            else {
                ctx.setLineWidth(max(2,item.width*4));ctx.setLineCap(.round);ctx.setLineJoin(.round)
                ctx.move(to:a)
                if item.points.count == 1 { ctx.addLine(to:CGPoint(x:a.x+0.01,y:a.y)) }
                else { for p in item.points.dropFirst() { ctx.addLine(to:p) } }
                ctx.replacePathWithStrokedPath();ctx.clip()
            }
            ctx.concatenate(transform.inverted());ctx.clear(bounds);ctx.draw(base,in:bounds)
        case .mosaic:
            guard rect.width > 0,rect.height > 0 else { return }
            // Work on the covered pixels only; the rest of a long capture is untouched.
            let width=Int(rect.width),height=Int(rect.height)
            let source=try pixels(rect)
            guard let target=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue),
                  let bytes=target.data?.assumingMemoryBound(to:UInt8.self) else { throw CaptureFailure.invalidImage }
            target.draw(source,in:CGRect(x:0,y:0,width:width,height:height))
            let block=max(1,Int((item.options.strength*scale).rounded()))
            for y in stride(from:0,to:height,by:block) { for x in stride(from:0,to:width,by:block) {
                let right=min(x+block,width),top=min(y+block,height),count=(right-x)*(top-y)
                var red=0,green=0,blue=0,alpha=0
                for row in y..<top {
                    var pixel=bytes+((height-1-row)*width+x)*4
                    for _ in x..<right { red += Int(pixel[0]);green += Int(pixel[1]);blue += Int(pixel[2]);alpha += Int(pixel[3]);pixel += 4 }
                }
                let mean=(UInt8(red/count),UInt8(green/count),UInt8(blue/count),UInt8(alpha/count))
                for row in y..<top {
                    var pixel=bytes+((height-1-row)*width+x)*4
                    for _ in x..<right { pixel[0]=mean.0;pixel[1]=mean.1;pixel[2]=mean.2;pixel[3]=mean.3;pixel += 4 }
                }
            } }
            guard let output=target.makeImage() else { throw CaptureFailure.invalidImage }
            ctx.clip(to:raw);ctx.concatenate(transform.inverted());ctx.clear(rect);ctx.draw(output,in:rect)
        case .blur:
            guard rect.width > 0,rect.height > 0 else { return }
            // A Gaussian fades out within a few radii, so that margin gives the same result as the whole picture.
            let radius=item.options.strength*scale,margin=radius*5+4
            let area=rect.insetBy(dx:-margin,dy:-margin).integral.intersection(bounds)
            let input=CIImage(cgImage:try pixels(area)).transformed(by:CGAffineTransform(translationX:area.minX,y:area.minY))
            let blurred=input.clampedToExtent().applyingFilter("CIGaussianBlur",parameters:[kCIInputRadiusKey:radius]).cropped(to:bounds)
            guard let output=effectContext.createCGImage(blurred,from:rect) else { throw CaptureFailure.invalidImage }
            ctx.clip(to:raw);ctx.concatenate(transform.inverted());ctx.clear(rect);ctx.draw(output,in:rect)
        case .magnifier:
            guard rect.width > 1,rect.height > 1 else { return }
            let sample=CGRect(x:rect.midX-rect.width/item.options.zoom/2,y:rect.midY-rect.height/item.options.zoom/2,width:rect.width/item.options.zoom,height:rect.height/item.options.zoom).intersection(bounds)
            let image=try pixels(sample.integral)
            if item.options.ellipse { ctx.addEllipse(in:raw);ctx.clip() } else { ctx.clip(to:raw) }
            ctx.concatenate(transform.inverted());ctx.clear(rect);ctx.interpolationQuality = .high;ctx.draw(image,in:rect)
            ctx.setStrokeColor(item.color.cgColor);ctx.setLineWidth(max(1,item.width*scale))
            if item.options.ellipse { ctx.strokeEllipse(in:rect.insetBy(dx:item.width*scale/2,dy:item.width*scale/2)) } else { ctx.stroke(rect.insetBy(dx:item.width*scale/2,dy:item.width*scale/2)) }
        case .watermark:
            guard !item.text.isEmpty else { return }
            let area=raw.width > 1 && raw.height > 1 ? raw : bounds.applying(transform.inverted())
            ctx.clip(to:area);ctx.setAlpha(item.options.opacity)
            ctx.translateBy(x:area.midX,y:area.midY);ctx.rotate(by:item.options.angle * .pi/180)
            NSGraphicsContext.saveGraphicsState();defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current=NSGraphicsContext(cgContext:ctx,flipped:false)
            let font=NSFont.systemFont(ofSize:max(18,item.width*6),weight:.medium),attributes:[NSAttributedString.Key:Any]=[.font:NSFont.systemFont(ofSize:max(18,item.width*6),weight:.medium),.foregroundColor:item.color]
            let size=(item.text as NSString).size(withAttributes:attributes),extent=hypot(area.width,area.height)
            let stepX=max(40,size.width+font.pointSize*2),stepY=max(30,size.height+font.pointSize*2)
            for y in stride(from:-Double(extent),through:Double(extent),by:Double(stepY)) { for x in stride(from:-Double(extent),through:Double(extent),by:Double(stepX)) { (item.text as NSString).draw(at:CGPoint(x:x,y:y),withAttributes:attributes) } }
        default:break
        }
    }
}
private extension CGAffineTransform { var determinant:CGFloat { a*d-b*c } }
