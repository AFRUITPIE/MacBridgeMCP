import MacBridgeHelperKit
import MacBridgeIPC
import SwiftUI

/// How to add MacBridgeMCP to an assistant that runs local MCP servers.
struct ConnectView: View {
    let model: AppModel
    @State private var client = Client.claude

    enum Client: String, CaseIterable, Identifiable {
        case claude, gemini, codex
        var id: String { rawValue }
        var title: String {
            switch self {
            case .claude: "Claude"
            case .gemini: "Gemini CLI"
            case .codex: "Codex"
            }
        }
        var hint: LocalizedStringKey {
            switch self {
            case .claude: "Add this to the `mcpServers` section of your Claude configuration."
            case .gemini: "Add this to `~/.gemini/settings.json`."
            case .codex: "Add this to `~/.codex/config.toml`."
            }
        }
    }

    private var configuration: String {
        if case .print(let text) = HelperCommandLine.parse(["--print-config", client.rawValue], executablePath: model.helperPath, version: AppModel.version) {
            return text
        }
        return ""
    }

    var body: some View {
        Form {
            Section {
                Picker("Assistant", selection: $client) {
                    ForEach(Client.allCases) { Text($0.title).tag($0) }
                }
                Text(client.hint).foregroundStyle(.secondary)
                Text(configuration)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(.quaternary, in: .rect(cornerRadius: 6))
                HStack {
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(configuration, forType: .string)
                    }
                }
            } footer: {
                Text("Assistants start MacBridgeMCP's helper when they need it. They only see what you share on the Sharing tab.")
            }

            Section("Connected Now") {
                if model.sessions.isEmpty {
                    Text("No assistants connected.").foregroundStyle(.secondary)
                } else {
                    ForEach(model.sessions) { session in
                        LabeledContent(session.client.name) {
                            Text(session.connectedAt, style: .relative)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
