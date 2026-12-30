import LLM
import XCTest
@testable import DesertAntCLI

final class MultimodalVisionTests: XCTestCase {
    func testNativeToolTemplatePreservesImagePlaceholdersForQwen4() throws {
        let tinyImage = try LLMImage(width: 2, height: 2, rgb: Data(repeating: 0xFF, count: 12))
        let messages: [LLMMessage] = [
            .user("What color is this image?", images: [tinyImage]),
        ]
        let rendered = try ServeToolCodec.renderNativePrompt(
            chatFormat: .qwen4,
            messages: messages,
            tools: [],
            thinking: false
        )
        XCTAssertTrue(
            rendered.contains("<|vision_start|><|image_pad|><|vision_end|>"),
            "Qwen4 native template must preserve image placeholder tokens: \(rendered)"
        )
        XCTAssertTrue(rendered.contains("What color is this image?"))
    }

    func testNativeToolTemplatePreservesMultipleImagesInOrder() throws {
        let img1 = try LLMImage(width: 2, height: 2, rgb: Data(repeating: 0xF0, count: 12))
        let img2 = try LLMImage(width: 2, height: 2, rgb: Data(repeating: 0x0F, count: 12))
        let messages: [LLMMessage] = [
            .user(parts: [
                .text("First: "),
                .image(img1),
                .text(" Second: "),
                .image(img2),
            ]),
        ]
        let rendered = try ServeToolCodec.renderNativePrompt(
            chatFormat: .qwen4,
            messages: messages,
            tools: [],
            thinking: false
        )
        let count = rendered.components(separatedBy: "<|image_pad|>").count - 1
        XCTAssertEqual(count, 2, "Expected two image placeholders in order: \(rendered)")
    }
}
