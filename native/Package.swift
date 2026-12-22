// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "AbrysInference",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AbrysModels", targets: ["AbrysModels"]),
        .executable(name: "abrys-mlx-smoke", targets: ["MLXSmoke"]),
        .executable(name: "abrys-worker", targets: ["AbrysWorker"]),
        .executable(name: "abrys-models", targets: ["ModelsCommand"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.31.4"),
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.3.3"),
        // Keep the tokenizer on the compatible Jinja value representation.
        .package(url: "https://github.com/huggingface/swift-jinja", "2.3.0"..<"2.4.0"),
        .package(url: "https://github.com/hummingbird-project/hummingbird", exact: "2.29.0"),
        .package(url: "https://github.com/huggingface/swift-huggingface", exact: "0.13.0"),
        .package(url: "https://github.com/apple/swift-http-types", exact: "1.9.0"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle", exact: "2.13.0"),
        .package(url: "https://github.com/apple/swift-log", exact: "1.18.0"),
    ],
    targets: [
        .target(
            name: "AbrysModels",
            dependencies: [
                .product(name: "HuggingFace", package: "swift-huggingface"),
            ]
        ),
        .executableTarget(
            name: "MLXSmoke",
            dependencies: [
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
        .executableTarget(
            name: "AbrysWorker",
            dependencies: [
                "AbrysModels",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
        .executableTarget(
            name: "ModelsCommand",
            dependencies: ["AbrysModels"]
        ),
        .testTarget(
            name: "AbrysWorkerTests",
            dependencies: ["AbrysModels", "AbrysWorker"]
        ),
    ]
)
