// Launches a packaged Gancho.app on a disposable CI Mac and waits for its welcome window.
// usage: swift scripts/smoke-launch-macos.swift <Gancho.app>

import CoreGraphics
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

// A real launch reads this user's preferences, login items and clipboard.
guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else {
    fail("refusing to launch Gancho outside GitHub Actions")
}
guard CommandLine.arguments.count == 2 else {
    fail("usage: smoke-launch-macos.swift <Gancho.app>")
}

let app = Process()
app.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
    .appendingPathComponent("Contents/MacOS/Gancho")
app.arguments = ["-use-temp-durable-store"]

func windowSizes() -> [CGSize] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
    return (list as? [[String: Any]] ?? []).compactMap { window in
        guard window[kCGWindowOwnerPID as String] as? Int32 == app.processIdentifier,
            window[kCGWindowLayer as String] as? Int == 0,
            let bounds = window[kCGWindowBounds as String] as? NSDictionary
        else { return nil }
        return CGRect(dictionaryRepresentation: bounds)?.size
    }
}

func requireRunning() {
    guard app.isRunning else { fail("Gancho exited with status \(app.terminationStatus)") }
}

do { try app.run() } catch { fail("could not launch: \(error.localizedDescription)") }

// The welcome window is 520 × 420 points of content, plus a title bar on some versions.
let deadline = Date(timeIntervalSinceNow: 45)
while !windowSizes().contains(where: { $0.width == 520 && (420...460).contains($0.height) }) {
    requireRunning()
    guard Date() < deadline else {
        let sizes = windowSizes()
        app.terminate()
        fail("no welcome window after 45 s; visible windows: \(sizes)")
    }
    sleep(1)
}
sleep(3)
requireRunning()
app.terminate()
print("Gancho opened its welcome window and stayed running")
