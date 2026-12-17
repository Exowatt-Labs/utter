import ArgumentParser
import Foundation
import MCP
import UtterCore

/// `utter mcp`: MCP server over stdio. Scaffold stub, owned by the cli worker.
struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp", abstract: "Run the MCP server on stdio.")

    func run() async throws {
        throw UtterError.notImplemented("utter mcp")
    }
}
