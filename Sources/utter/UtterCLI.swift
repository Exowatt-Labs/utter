import ArgumentParser
import Foundation
import UtterCore

@main
struct UtterCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "utter",
        abstract: "Control Utter, search your dictation history and fix the dictionary.",
        version: UtterVersion.current,
        subcommands: [Version.self, MCPCommand.self]
    )
}

struct Version: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Print the Utter version.")

    @Flag(help: "Print JSON.") var json = false

    func run() throws {
        if json {
            print(#"{"version":"\#(UtterVersion.current)"}"#)
        } else {
            print(UtterVersion.current)
        }
    }
}
