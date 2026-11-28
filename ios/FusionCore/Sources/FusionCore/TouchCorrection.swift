import Foundation
import CoreGraphics

/// Port of the original TrueTap TouchModel / SpatialModel used by TouchCorrector.
/// Models live only for the keyboard session, as in the Android touch handler.
public final class TouchCorrection {
    private struct Stats { var x=0.0,y=0.0,vx=0.42*0.42,vy=0.34*0.34,n=0 }
    private var global=Stats()
    private var perKey:[String:Stats]=[:]
    public init() {}
    /// Fill the small gutters between key faces. Keep large blank areas (split
    /// keyboards, toolbars, and the space bar) outside the character targets.
    public static func nearest(point:CGPoint,frames:[String:CGRect],margin:CGFloat=4)->String? {
        guard point.x.isFinite,point.y.isFinite,margin.isFinite,margin>=0 else { return nil }
        func distance(_ rect:CGRect)->CGFloat {
            let dx=max(rect.minX-point.x,0,point.x-rect.maxX)
            let dy=max(rect.minY-point.y,0,point.y-rect.maxY)
            return dx*dx+dy*dy
        }
        return frames.filter {
            let rect=$0.value
            return rect.width>0 && rect.height>0 && rect.minX.isFinite && rect.minY.isFinite && rect.width.isFinite && rect.height.isFinite && rect.insetBy(dx:-margin,dy:-margin).contains(point)
        }.min { a,b in
            let da=distance(a.value),db=distance(b.value)
            if da != db { return da<db }
            let ca=pow(point.x-a.value.midX,2)+pow(point.y-a.value.midY,2)
            let cb=pow(point.x-b.value.midX,2)+pow(point.y-b.value.midY,2)
            return ca == cb ? a.key<b.key:ca<cb
        }?.key
    }
    private func params(_ code:String) -> (Double,Double,Double,Double) {
        let weight=Double(global.n)/(Double(global.n)+30)
        let x=global.x*weight,y=global.y*weight
        let vx=0.42*0.42+(global.vx-0.42*0.42)*weight,vy=0.34*0.34+(global.vy-0.34*0.34)*weight
        guard let key=perKey[code],key.n>0 else { return (x,y,sqrt(vx),sqrt(vy)) }
        let w=Double(key.n)/(Double(key.n)+25)
        return (x+(key.x-x)*w,y+(key.y-y)*w,sqrt(vx+(key.vx-vx)*w),sqrt(vy+(key.vy-vy)*w))
    }
    public func corrected(point:CGPoint,frames:[String:CGRect],codes:[String:String],learn:Bool,priors:[String:Double]=[:]) -> String? {
        guard let hitID=Self.nearest(point:point,frames:frames),let rect=frames[hitID] else { return nil }
        let predicted=priors.values.contains{$0.isFinite && $0>0}
        let anchored=abs(point.x-rect.midX)<=rect.width*0.3 && abs(point.y-rect.midY)<=rect.height*0.3
        // The centre 60% of every key remains directly selectable, even for an
        // unknown name or an extremely unlikely next character.
        let eligible=frames.filter {
            let frame=$0.value
            return frame.width>0 && frame.height>0 && frame.width.isFinite && frame.height.isFinite &&
                (predicted || codes[$0.key] != nil) && frame.insetBy(dx:-frame.width*0.2,dy:-frame.height*0.2).contains(point)
        }
        let average=priors.values.filter{$0.isFinite && $0>0}.reduce(0,+)/Double(max(1,priors.count))
        func likelihood(_ id:String,_ frame:CGRect)->Double {
            let spatial=score(point,frame,codes[id] ?? id)
            guard predicted else { return spatial }
            let probability=priors[id].flatMap{$0.isFinite && $0>0 ? $0:nil} ?? average
            // Limit the influence to neighbouring edges; a prior can never make
            // a remote key win or remove the target of a rare key.
            return spatial+0.35*max(-1.5,min(1.5,log(max(0.000001,probability)/max(0.000001,average))))
        }
        let winner:String
        if anchored || (!predicted && (!rect.contains(point) || codes[hitID]==nil)) { winner=hitID }
        else {
            winner=eligible.sorted{$0.key<$1.key}.max { likelihood($0.key,$0.value)<likelihood($1.key,$1.value) }?.key ?? hitID
        }
        // Gutter/prediction-selected taps are not ground truth for bias learning.
        if learn && (!predicted || anchored) && winner == hitID,rect.contains(point),let code=codes[winner] {
            let dx=Double((point.x-rect.midX)/rect.width),dy=Double((point.y-rect.midY)/rect.width)
            if dx*dx+dy*dy<=1.2 {
                update(&global,dx,dy,rate:0.01)
                var stats=perKey[code] ?? Stats();update(&stats,dx,dy,rate:0.05);perKey[code]=stats
            }
        }
        return winner
    }
    private func score(_ point:CGPoint,_ rect:CGRect,_ code:String) -> Double {
        let (x,y,sx,sy)=params(code),w=Double(rect.width)
        let dx=(Double(point.x-rect.midX)/w-x)/sx,dy=(Double(point.y-rect.midY)/w-y)/sy
        return -0.5*(dx*dx+dy*dy)-log(sx*sy)
    }
    private func update(_ stats:inout Stats,_ dx:Double,_ dy:Double,rate:Double) {
        stats.n+=1;let a=max(1/Double(stats.n),rate),ex=dx-stats.x,ey=dy-stats.y
        stats.x=min(0.5,max(-0.5,stats.x+a*ex));stats.y=min(0.5,max(-0.5,stats.y+a*ey))
        stats.vx=min(0.49,max(0.04,(1-a)*stats.vx+a*ex*ex));stats.vy=min(0.49,max(0.04,(1-a)*stats.vy+a*ey*ey))
    }
}
