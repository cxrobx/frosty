// Watches whether other apps see Frosty's reserved strip.
//
// Apps place things above the Dock with NSScreen.visibleFrame. Frosty reserves
// its strip with SLSSetDockRectWithOrientation; this logs, every 2 s and on
// every screen-parameter change, what a long-running app sees next to what the
// window server holds, so the moment they disagree is on record.
//
//   swift scripts/reservation-watch.swift            # logs to stdout
//
// Columns: dock rect (window server), each screen's visibleFrame bottom inset
// as this process sees it, where the real Dock's windows are, Frosty's bar.

import AppKit

typealias MainConnection = @convention(c) () -> Int32
typealias GetDockRect = @convention(c) (Int32, UnsafeMutablePointer<CGRect>,
                                        UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32
let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
let mainConnection = unsafeBitCast(dlsym(sky, "SLSMainConnectionID"), to: MainConnection.self)
let getDockRect = unsafeBitCast(dlsym(sky, "SLSGetDockRectWithOrientation"), to: GetDockRect.self)

let stamp = DateFormatter()
stamp.dateFormat = "HH:mm:ss"

func r(_ rect: CGRect) -> String {
    "\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))"
}

func windows(owner: String, layer: Int) -> [String] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.compactMap { w in
        guard w[kCGWindowOwnerName as String] as? String == owner,
              w[kCGWindowLayer as String] as? Int == layer,
              let b = w[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: b) else { return nil }
        return r(rect)
    }
}

var last = ""
func sample(_ why: String) {
    var rect = CGRect.zero, reason: Int32 = 0, orientation: Int32 = 0
    _ = getDockRect(mainConnection(), &rect, &reason, &orientation)
    let screens = NSScreen.screens.map { s in
        "\(s.localizedName.prefix(12)) x=\(Int(s.frame.minX)) inset=\(Int(s.visibleFrame.minY - s.frame.minY))"
    }.joined(separator: " | ")
    let line = "dockRect=\(r(rect)) o=\(orientation) | \(screens) | dock=\(windows(owner: "Dock", layer: 20)) | frosty=\(windows(owner: "Frosty", layer: 20))"
    if line != last || why != "tick" {
        print("\(stamp.string(from: Date())) [\(why)] \(line)")
        fflush(stdout)
        last = line
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                       object: nil, queue: .main) { _ in sample("screen-params") }
Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in sample("tick") }
sample("start")
app.run()
