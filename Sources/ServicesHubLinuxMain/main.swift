// Linux only (#40): on macOS the package builds just the shared core, and this
// executable only says where the Mac's command line lives.
#if os(Linux)
import ServicesHubLinuxKit

ServicesHubLinuxMain.run(Array(CommandLine.arguments.dropFirst()))
#else
import Foundation

FileHandle.standardError.write(Data("services-hub: this SwiftPM build is the Linux command line; on macOS use the app's bundled `services-hub` (docs/CLI.md).\n".utf8))
exit(2)
#endif
