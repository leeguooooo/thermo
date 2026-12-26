import CoreGraphics

/// Where a recording moves in on what is being clicked. Worked out from the recorded pointer once; the same
/// time always gives the same view, so the preview and the export match.
struct CaptureAutoZoom {
    /// Clicks closer together than this belong to one visit: moving out and back in between would be restless.
    static let gap=3.5
    static let lead=0.6,hold=1.8,travel=0.5
    private struct Visit { var stops:[(time:Double,point:CGPoint)]; var end:Double }
    private let visits:[Visit]
    private let level:Double

    /// Points are in the pixels of the recording, like `crop`; clicks outside the crop are not in the picture.
    init(pointers:[CaptureArchivedPointer],size:CGSize,crop:CGRect,level:Double) {
        var visits:[Visit]=[],pressed=false
        for pointer in pointers {
            let down=pointer.sample.buttons != 0
            defer { pressed=down }
            guard down,let x=pointer.sample.x,let y=pointer.sample.y else { continue }
            let point=CGPoint(x:x*size.width,y:y*size.height)
            guard crop.contains(point) else { continue }
            guard let last=visits.last,pointer.time-last.end <= Self.gap else { visits.append(.init(stops:[(pointer.time,point)],end:pointer.time));continue }
            visits[visits.count-1].end=pointer.time
            // While dragging, follow in steps instead of shaking along.
            let stop=last.stops[last.stops.count-1]
            if !pressed || pointer.time-stop.time >= Self.travel && hypot(point.x-stop.point.x,point.y-stop.point.y) > crop.width*0.05 {
                visits[visits.count-1].stops.append((pointer.time,point))
            }
        }
        self.visits=visits;self.level=level
    }
    private static func ease(_ value:Double) -> Double { let t=min(1,max(0,value));return t*t*(3-2*t) }

    /// The part of the crop to show, in the crop's own shape and never beyond its edges.
    func view(at time:Double,crop:CGRect) -> CGRect {
        guard level > 1,let visit=visits.last(where:{ $0.stops[0].time-Self.lead <= time }),time < visit.end+Self.hold+Self.lead else { return crop }
        let first=visit.stops[0]
        let amount=min(Self.ease((time-first.time+Self.lead)/Self.lead),1-Self.ease((time-visit.end-Self.hold)/Self.lead))
        var focus=first.point,before=first.time
        for stop in visit.stops.dropFirst() {
            let start=max(before,stop.time-Self.travel)
            guard time > start else { break }
            let share=stop.time > start ? Self.ease((time-start)/(stop.time-start)) : 1
            focus.x += (stop.point.x-focus.x)*share;focus.y += (stop.point.y-focus.y)*share
            before=stop.time
        }
        let scale=1+(level-1)*amount,width=crop.width/scale,height=crop.height/scale
        return CGRect(x:min(crop.maxX-width,max(crop.minX,focus.x-width/2)),y:min(crop.maxY-height,max(crop.minY,focus.y-height/2)),width:width,height:height)
    }
}
