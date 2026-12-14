// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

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
