import Foundation
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers

@main
struct MLXSmoke {
    static func main() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 2 else {
            print("Usage: abrys-mlx-smoke <local-model-directory> <prompt>")
            Foundation.exit(64)
        }

        let modelDirectory = URL(fileURLWithPath: arguments[0], isDirectory: true)
        let model = try await LLMModelFactory.shared.loadContainer(
            from: modelDirectory,
            using: #huggingFaceTokenizerLoader()
        )
        let session = ChatSession(
            model,
            generateParameters: GenerateParameters(maxTokens: 64, temperature: 0)
        )
        for try await text in session.streamResponse(to: arguments[1]) {
            try FileHandle.standardOutput.write(contentsOf: Data(text.utf8))
        }
        try FileHandle.standardOutput.write(contentsOf: Data("\n".utf8))
    }
}
