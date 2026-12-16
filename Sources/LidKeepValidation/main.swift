import Darwin
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
do {
    if arguments.first == "--probe" {
        try RuntimeProbe.run(Array(arguments.dropFirst()))
    } else {
        IdentityProbe.run(arguments)
    }
} catch {
    fputs("\(error.localizedDescription)\n", stderr)
    exit(1)
}
