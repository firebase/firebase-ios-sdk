// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

#if compiler(>=6.4) && (FoundationModelsFake || canImport(FoundationModels)) && canImport(ImageIO)
  import CoreGraphics
  import Foundation
  #if FoundationModelsFake
    import FoundationModelsFake
  #else
    import FoundationModels
  #endif
  import GeminiAPIClient
  import GeminiTestUtilities
  import Testing
  #if !FoundationModelsFake && canImport(Vision) && canImport(CoreImage) && !targetEnvironment(simulator)
    import Vision
  #endif

  @testable import GeminiLanguageModel

  /// Integration tests for tools that take an `ImageReference`, which resolve an image in the
  /// transcript by its attachment label.
  ///
  /// The prompts deliberately don't mention the labels, so the tools only work if the model is
  /// shown each label with its image. Tests using a custom `ImageCodeTool` build on all Apple
  /// platforms (including iOS Simulators, where CI runs them) and with `FoundationModelsFake`,
  /// ensuring the model must call the tool because the verification codes aren't visible in the
  /// solid-color images. Tests using Vision's `BarcodeReaderTool` and `OCRTool` also run on macOS
  /// and physical devices.
  @Suite(
    "Image Reference Tool Integration Tests",
    .requireFoundationModels,
    .tags(.integration),
    .timeLimit(.minutes(2))
  )
  struct ImageReferenceToolIntegrationTests {
    // MARK: - Custom ImageReference Tool

    /// A labeled image and its expected tool-returned verification code.
    private struct Fixture: Sendable {
      /// The attachment label.
      let label: String

      /// The solid color used to generate the image.
      let color: TestImages.Color

      /// The opaque verification code returned by `ImageCodeTool` for this image's color.
      let code: String
    }

    /// The default labeled image fixtures used by the custom tool integration tests.
    private static let fixtures = [
      Fixture(label: "image-a", color: .red, code: "CODE-7F3A9C"),
      Fixture(label: "image-b", color: .blue, code: "CODE-2B8E41"),
    ]

    /// The lookup table mapping each fixture's color to its verification code.
    private static let codesByColor = Dictionary(
      uniqueKeysWithValues: fixtures.map { ($0.color, $0.code) }
    )

    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends, [1, 2]
    )
    @available(macOS 27.0, iOS 27.0, watchOS 27.0, visionOS 27.0, *)
    func toolResolvesLabeledImagesWithoutLabelsInPrompt(
      backend: IntegrationTestingBackend,
      imageCount: Int
    ) async throws {
      let model = try await backend.makeModel()
      let tool = ImageCodeTool(codesByColor: Self.codesByColor)
      let session = LanguageModelSession(model: model, tools: [tool])
      let activeFixtures = Array(Self.fixtures.prefix(imageCount))
      let images = try activeFixtures.map { try TestImages.solid($0.color) }
      let prompt =
        imageCount == 1
        ? "Use the getImageCode tool on this image. Reply with the exact verification code."
        : """
        Use the getImageCode tool on each of these images. Reply with the exact verification code \
        for each image, in order.
        """

      let response = try await session.respond {
        prompt
        for (image, fixture) in zip(images, activeFixtures) {
          Attachment(image).label(fixture.label)
        }
      }

      let (calledLabels, toolOutputs) = try Self.extractToolResults(from: session.transcript)
      #expect(Set(calledLabels) == Set(activeFixtures.map(\.label)))
      for fixture in activeFixtures {
        #expect(toolOutputs.contains { $0.contains(fixture.code) })
        #expect(response.content.localizedCaseInsensitiveContains(fixture.code))
      }
    }

    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends
    )
    @available(macOS 27.0, iOS 27.0, watchOS 27.0, visionOS 27.0, *)
    func toolMatchesLabelToCorrectImageByVisualContent(
      backend: IntegrationTestingBackend
    ) async throws {
      let model = try await backend.makeModel()
      let tool = ImageCodeTool(codesByColor: Self.codesByColor)
      let session = LanguageModelSession(model: model, tools: [tool])
      let redImage = try TestImages.solid(.red)
      let blueImage = try TestImages.solid(.blue)

      let response = try await session.respond {
        """
        Use the getImageCode tool on the blue image only. Do not call the tool on the red image. \
        Reply with the exact verification code for the blue image.
        """
        Attachment(redImage).label("alpha-photo")
        Attachment(blueImage).label("beta-photo")
      }

      let (calledLabels, toolOutputs) = try Self.extractToolResults(from: session.transcript)
      let blueCode = try #require(Self.codesByColor[.blue])
      let redCode = try #require(Self.codesByColor[.red])
      #expect(Set(calledLabels) == ["beta-photo"])
      #expect(toolOutputs.contains { $0.contains(blueCode) })
      #expect(response.content.localizedCaseInsensitiveContains(blueCode))
      #expect(!response.content.localizedCaseInsensitiveContains(redCode))
    }

    // MARK: - Vision Tools

    // Vision's `BarcodeReaderTool` and `OCRTool` aren't available in simulator SDKs (as of Xcode
    // 27.3).
    #if !FoundationModelsFake && canImport(Vision) && canImport(CoreImage) && !targetEnvironment(simulator)
      /// A Vision tool that reads content from an attached image.
      enum VisionTool: String, CaseIterable, Sendable {
        /// Vision's `BarcodeReaderTool`, which reads QR codes and other barcodes.
        case barcodeReader

        /// Vision's `OCRTool`, which reads text.
        case ocr

        /// The content to put in each attached image, in order.
        var payloads: [String] {
          switch self {
          case .barcodeReader: ["GLM-QR-7F3A9C", "GLM-QR-2B8E41"]
          case .ocr: ["ZEBRA 4821", "MANGO 9370"]
          }
        }

        /// The tool to give the session.
        @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
        var tool: any Tool {
          switch self {
          case .barcodeReader: BarcodeReaderTool()
          case .ocr: OCRTool()
          }
        }

        /// A short description of the tool and what it reads, for use in prompts.
        var promptDescription: (tool: String, content: String) {
          switch self {
          case .barcodeReader: ("barcode reader tool", "encoded text of the barcode")
          case .ocr: ("text recognition tool", "text")
          }
        }

        /// Creates an image containing the given payload.
        ///
        /// - Parameter payload: The content to put in the image.
        /// - Returns: A QR code or an image of text.
        func image(containing payload: String) throws -> CGImage {
          switch self {
          case .barcodeReader: try TestImages.qrCode(payload)
          case .ocr: try TestImages.text(payload)
          }
        }
      }

      /// A Vision tool and the number of labeled images to attach.
      struct VisionScenario: Sendable, CustomTestStringConvertible {
        /// The tool to give the session.
        let visionTool: VisionTool

        /// The number of labeled images to attach.
        let imageCount: Int

        /// A short description of the scenario shown in test results.
        var testDescription: String { "\(visionTool.rawValue), \(imageCount) image(s)" }

        /// Every combination of tool and one or two images.
        static let all = VisionTool.allCases.flatMap { visionTool in
          [1, 2].map { VisionScenario(visionTool: visionTool, imageCount: $0) }
        }
      }

      @Test(
        .requireIntegrationTestingBackend,
        arguments: IntegrationTestingBackend.availableBackends, VisionScenario.all
      )
      @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
      func visionToolResolvesLabeledImagesWithoutLabelsInPrompt(
        backend: IntegrationTestingBackend,
        scenario: VisionScenario
      ) async throws {
        let visionTool = scenario.visionTool
        let imageCount = scenario.imageCount
        let model = try await backend.makeModel()
        let session = LanguageModelSession(model: model, tools: [visionTool.tool])
        let payloads = Array(visionTool.payloads.prefix(imageCount))
        let labels = ["image-a", "image-b"].prefix(imageCount)
        let images = try payloads.map { try visionTool.image(containing: $0) }
        let (toolName, content) = visionTool.promptDescription
        let prompt =
          imageCount == 1
          ? "Use the \(toolName) on this image. Reply with the exact \(content)."
          : """
          Use the \(toolName) on each of these images. Reply with the exact \(content) of each \
          image, in order.
          """

        let response = try await session.respond {
          prompt
          for (image, label) in zip(images, labels) {
            Attachment(image).label(label)
          }
        }

        let (calledLabels, toolOutputs) = try Self.extractToolResults(from: session.transcript)
        #expect(Set(calledLabels) == Set(labels))
        let normalizedToolOutputs = toolOutputs.map { $0.filter { !$0.isWhitespace } }
        let normalizedResponse = response.content.filter { !$0.isWhitespace }
        for payload in payloads {
          let normalizedPayload = payload.filter { !$0.isWhitespace }
          #expect(normalizedToolOutputs.contains { $0.contains(normalizedPayload) })
          #expect(normalizedResponse.localizedCaseInsensitiveContains(normalizedPayload))
        }
      }
    #endif  // !FoundationModelsFake && canImport(Vision) && canImport(CoreImage) && ...

    // MARK: - Helpers

    /// Extracts called `attachmentLabel` arguments and tool output strings from a transcript.
    ///
    /// - Parameter transcript: The session transcript to inspect.
    /// - Returns: The called attachment labels and concatenated tool output strings, in order.
    @available(macOS 27.0, iOS 27.0, watchOS 27.0, visionOS 27.0, *)
    private static func extractToolResults(
      from transcript: Transcript
    ) throws -> (calledLabels: [String], toolOutputs: [String]) {
      var calledLabels: [String] = []
      var toolOutputs: [String] = []
      for entry in transcript {
        switch entry {
        case .toolCalls(let toolCalls):
          for call in toolCalls {
            let image = try call.arguments.value(GeneratedContent.self, forProperty: "image")
            calledLabels.append(try image.value(String.self, forProperty: "attachmentLabel"))
          }
        case .toolOutput(let toolOutput):
          toolOutputs.append(toolOutput.segments.map(\.description).joined())
        default:
          break
        }
      }
      return (calledLabels, toolOutputs)
    }
  }

  // MARK: - ImageCodeTool

  /// A custom tool that takes an `ImageReference`, resolves the attachment in the session's
  /// transcript history, and returns a verification code keyed by the resolved image's color.
  @available(macOS 27.0, iOS 27.0, watchOS 27.0, visionOS 27.0, *)
  @available(tvOS, unavailable)
  private struct ImageCodeTool: FoundationModelsTool {
    /// The name of the tool exposed to the model.
    let name = "getImageCode"

    /// The description of the tool exposed to the model.
    ///
    /// The `attachmentLabel` guidance mirrors Apple's `BarcodeReaderTool` and `OCRTool`
    /// descriptions verbatim.
    let description = """
      Returns the verification code for an image attached to the conversation. \
      The image argument's attachmentLabel must be the label of an attached image \
      (the identifier shown with the image), not a schema reference, $ref, or type name.
      """

    /// Maps each resolved image color to the verification code returned by the tool.
    let codesByColor: [TestImages.Color: String]

    /// The session's transcript history, used to resolve image references.
    @SessionProperty(\.history)
    var history

    /// The arguments accepted by `ImageCodeTool`.
    @Generable
    @available(macOS 27.0, iOS 27.0, watchOS 27.0, visionOS 27.0, *)
    @available(tvOS, unavailable)
    struct Arguments {
      /// The reference to the attached image to inspect.
      @Guide(description: "The label of the image to analyze.")
      var image: ImageReference
    }

    /// An error thrown when an image reference can't be resolved or mapped to a code.
    struct LookupError: Error, CustomStringConvertible {
      /// A description of the failure.
      let description: String
    }

    /// Resolves `arguments.image` in the session history and returns the code for its color.
    ///
    /// - Parameter arguments: The tool arguments containing the image reference.
    /// - Returns: The verification code for the resolved image.
    /// - Throws: `LookupError` if the label doesn't match an image in the transcript or if the
    ///   resolved image's color has no configured code.
    func call(arguments: Arguments) async throws -> String {
      guard let attachment = arguments.image.resolved(in: history) else {
        throw LookupError(
          description: "No image in transcript with label '\(arguments.image.attachmentLabel)'."
        )
      }
      let color = try TestImages.quadrantColors(of: attachment.cgImage).topLeft
      guard let code = codesByColor[color] else {
        throw LookupError(
          description:
            "Unexpected color '\(color)' for image label '\(arguments.image.attachmentLabel)'."
        )
      }
      return code
    }
  }
#endif  // compiler(>=6.4) && (FoundationModelsFake || canImport(FoundationModels)) && ...
