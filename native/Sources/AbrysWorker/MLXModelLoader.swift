import Foundation
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers

/// Loads the pinned snapshot with the same MLX API as the smoke executable.
/// A local directory is passed, so load never fetches files.
struct MLXModelLoader: ModelLoader {
    func load(modelID: String, directory: URL) async throws -> any LoadedModelHandle {
        let container = try await LLMModelFactory.shared.loadContainer(
            from: directory,
            using: #huggingFaceTokenizerLoader()
        )
        return MLXLoadedModel(modelID: modelID, container: container)
    }
}

struct MLXLoadedModel: LoadedModelHandle {
    let modelID: String
    let container: ModelContainer
}
