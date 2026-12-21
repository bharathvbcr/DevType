// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LocalLLMRuntime",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "LocalLLMRuntime",
            targets: ["LocalLLMRuntime"]
        )
    ],
    targets: [
        .binaryTarget(
            name: "llama",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b13580/llama-b13580-xcframework.zip",
            checksum: "9f67081f6537ebf5ce37e7ec22368affc07450da94865570daccfe64768ccb72"
        ),
        .target(
            name: "CLocalLLMRuntime",
            dependencies: ["llama"],
            publicHeadersPath: "include",
            cxxSettings: [
                .define("LOCAL_LLM_RUNTIME_VERSION", to: "\"1.0.0\"")
            ],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("Foundation"),
                .linkedFramework("Metal"),
                .linkedLibrary("c++")
            ]
        ),
        .target(
            name: "LocalLLMRuntime",
            dependencies: ["CLocalLLMRuntime"]
        )
    ],
    cxxLanguageStandard: .cxx17
)
