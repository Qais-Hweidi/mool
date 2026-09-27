import AppKit

if let i = CommandLine.arguments.firstIndex(of: "--dump-icons"),
   CommandLine.arguments.count > i + 1 {
    MenubarIcon.dump(to: CommandLine.arguments[i + 1])
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menubar only, no Dock icon
app.run()
