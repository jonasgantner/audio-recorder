import Foundation
import RealtimeAudio

/// Maps hardware host time to the saved timeline. Pauses remove time, rather than
/// writing silence. The active start boundary excludes microphone warm-up audio.
struct CaptureClock {
    let start: UInt64
    private(set) var activeStart: UInt64
    private(set) var removed: UInt64 = 0
    private(set) var pausedAt: UInt64?
    init(start: UInt64) { self.start=start;activeStart=start }
    mutating func pause(at host: UInt64) { if pausedAt == nil { pausedAt=max(host,activeStart) } }
    mutating func resume(at host: UInt64) {
        guard let pausedAt else { return }
        removed += host>=pausedAt ? host-pausedAt : 0
        activeStart=host;self.pausedAt=nil
    }
    func adjusted(_ host: UInt64) -> UInt64 { host>=removed ? host-removed : 0 }
    func end(at host: UInt64) -> UInt64 { adjusted(pausedAt ?? host) }
    func elapsed(at host: UInt64) -> Double { let end=end(at:host);return end>=start ? CRHostSeconds(end-start):0 }
    func slice(host: UInt64,frames: UInt32,rate: Double,until: UInt64? = nil) -> (skip:Int,frames:UInt32,host:UInt64)? {
        guard rate>0,frames>0 else { return nil }
        let tick=CRHostSeconds(1)
        let skip=host<activeStart ? min(Int(frames),Int((Double(activeStart-host)*tick*rate).rounded(.up))) : 0
        let first=host+UInt64(Double(skip)/rate/tick)
        var count=Int(frames)-skip
        if let until {
            guard first<until else { return nil }
            count=min(count,Int((Double(until-first)*tick*rate).rounded(.down)))
        }
        guard count>0 else { return nil }
        return (skip,UInt32(count),adjusted(first))
    }
}
