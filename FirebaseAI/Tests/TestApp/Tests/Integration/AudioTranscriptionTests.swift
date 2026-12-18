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

import FirebaseAILogic
import FirebaseAITestApp
import SwiftUI
import Testing

@Suite(.serialized)
struct AudioTranscriptionTests {
  @Test(arguments: InstanceConfig.defaultConfigs)
  func `plain verbatim audio transcription returns text part`(_ config: InstanceConfig)
    async throws {
    let model = FirebaseAI.componentInstance(config).generativeModel(
      modelName: ModelNames.gemini3_5_TranscribePreview,
      generationConfig: GenerationConfig(
        audioTranscriptionConfig: AudioTranscriptionConfig(mode: .verbatim)
      )
    )
    let audioFile = try #require(
      NSDataAsset(name: "hello"), "Missing audio file 'hello.wav' in Assets"
    )
    let audioPart = InlineDataPart(data: audioFile.data, mimeType: "audio/wav")

    let response = try await model.generateContent(audioPart)

    let text = try #require(response.text)
    #expect(text.lowercased().contains("hello"))
    #expect(response.audioTranscriptionParts.isEmpty)
  }

  @Test(arguments: InstanceConfig.defaultConfigs)
  func `structured audio transcription returns speaker label and word timestamps`(
    _ config: InstanceConfig
  ) async throws {
    let model = FirebaseAI.componentInstance(config).generativeModel(
      modelName: ModelNames.gemini3_5_TranscribePreview,
      generationConfig: GenerationConfig(
        audioTranscriptionConfig: AudioTranscriptionConfig(
          mode: .verbatim,
          diarization: true,
          wordTimestamp: true
        )
      )
    )
    let audioFile = try #require(
      NSDataAsset(name: "hello"), "Missing audio file 'hello.wav' in Assets"
    )
    let audioPart = InlineDataPart(data: audioFile.data, mimeType: "audio/wav")

    let response = try await model.generateContent(audioPart)

    #expect(!response.audioTranscriptionParts.isEmpty)
    #expect(response.text == nil)
    let firstPart = try #require(response.audioTranscriptionParts.first)
    let speakerLabel = try #require(firstPart.speakerLabel)
    #expect(!speakerLabel.isEmpty)
    #expect(!firstPart.words.isEmpty)
    let firstWord = try #require(firstPart.words.first)
    #expect(!firstWord.word.isEmpty)
    #expect(firstWord.startOffset != nil)
    #expect(firstWord.endOffset != nil)
  }
}
