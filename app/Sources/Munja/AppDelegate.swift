import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var controller: MunjaController!
    private var termSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller = MunjaController()
        controller.start()

        // run.sh relaunches with SIGTERM. Flush everything before exiting so a
        // relaunch restores the exact draft, caret, scroll position and frame.
        signal(SIGTERM, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        src.setEventHandler { [weak self] in
            self?.controller.flushSync()
            exit(0)
        }
        src.resume()
        termSource = src
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        controller?.flushSync()
        return .terminateNow
    }

    // An accessory app has no windows to reopen; never let AppKit do anything clever.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { false }
}
