// Renders Juno's app icon to a 1024 px PNG with the shared artwork in Sources/Theme.swift.
// build.sh compiles this as main.swift together with Theme.swift. One icon for every theme.
//   make_icon <out.png>
import AppKit

let out = CommandLine.arguments[1]
try! IconArt.png(size: 1024)!.write(to: URL(fileURLWithPath: out))
