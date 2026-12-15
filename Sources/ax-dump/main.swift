// ax-dump: prints the Accessibility tree of the frontmost app (or a pid), the stand-in for Xcode's Accessibility
// Inspector when building with the Command Line Tools only. Needs Accessibility permission for the terminal app it
// runs in; it never requests it. Titles and values are printed only with --titles.
import Foundation
import SightlinePlatform

let usage = """
    usage: ax-dump [--pid N] [--depth N] [--children N] [--max N] [--window] [--at X,Y] [--titles] [--env]

      Dumps the Accessibility tree of the frontmost app (or --pid N): role/subrole, frame in desktop points (origin
      top-left of the main display), focused, canFocus (AXFocused settable), child count, and window ids.

      --pid N        dump this process instead of the frontmost app
      --depth N      levels below the root (default 8)
      --children N   children listed per element (default 40)
      --max N        stop after N elements (default 2000)
      --window       start at the app's focused window
      --at X,Y       print the element chain at desktop point X,Y up to its window (pane debugging)
      --titles       also print titles, descriptions and string values (private content: off by default)
      --env          print permission state, private-symbol availability and the frontmost app
      --delay S      wait S seconds first (to switch to the app to inspect)
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(64)
}

var options = AXDumpOptions()
var showEnvironment = false
var delay = 0.0
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
    let flag = arguments.removeFirst()
    func value() -> String {
        guard !arguments.isEmpty else { fail("\(flag) needs a value\n\n\(usage)") }
        return arguments.removeFirst()
    }
    func number(_ text: String) -> Int {
        guard let n = Int(text), n >= 0 else { fail("\(flag): not a non-negative number: \(text)") }
        return n
    }
    switch flag {
    case "--pid":
        let text = value()
        guard let pid = pid_t(exactly: number(text)), pid > 0 else { fail("--pid: not a process id: \(text)") }
        options.pid = pid
    case "--depth": options.maxDepth = number(value())
    case "--children": options.maxChildren = number(value())
    case "--max": options.maxElements = number(value())
    case "--window": options.focusedWindowOnly = true
    case "--titles": options.includeText = true
    case "--env": showEnvironment = true
    case "--delay": delay = Double(value()) ?? 0
    case "--at":
        let parts = value().split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2 else { fail("--at expects X,Y in desktop points") }
        options.point = CGPoint(x: parts[0], y: parts[1])
    case "-h", "--help":
        print(usage)
        exit(0)
    default:
        fail("unknown option \(flag)\n\n\(usage)")
    }
}

if delay > 0 { Thread.sleep(forTimeInterval: delay) }
if showEnvironment {
    print(AXDump.environmentReport())
    if options.pid == nil && options.point == nil && !options.focusedWindowOnly { exit(0) }
}
guard AXTrust.isTrusted else {
    fail("""
        ax-dump: Accessibility permission is missing for the app running this command (for example Terminal).
        Grant it in System Settings > Privacy & Security > Accessibility, then run ax-dump again.
        """)
}
print(AXDump.render(options))
