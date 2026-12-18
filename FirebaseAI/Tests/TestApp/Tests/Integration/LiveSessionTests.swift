// Copyright 2025 Google LLC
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

import AVFoundation
@testable import struct FirebaseAILogic.APIConfig

@Suite(.serialized)
struct LiveSessionTests {
  private static let arguments = InstanceConfig.liveConfigs.flatMap { config in
    switch config.apiConfig.service {
    case .agentPlatform:
      [
        (config, ModelNames.gemini2_5_FlashLive),
      ]
    case .googleAI:
      [
        (config, ModelNames.gemini2_5_FlashLivePreview),
      ]
    }
  }

  /// Arguments for tests targeting Gemini 3.8 Live models (for example, `voiceActivity` messages
  /// and non-blocking function calling).
  private static let gemini3_8LiveArguments = InstanceConfig.liveConfigs.map { config in
    (config, ModelNames.gemini3_8_Live)
  }

  /// Arguments for extended thinking Live tests. Restrict to the Gemini Developer API until
  /// Agent Platform serves this model.
  private static let extendedThinkingArguments = InstanceConfig.liveConfigs.compactMap {
    config -> (InstanceConfig, String)? in
    switch config.apiConfig.service {
    case .googleAI:
      (config, ModelNames.gemini3_8_LiveExtendedThinking)
    case .agentPlatform:
      nil
    }
  }

  /// Arguments for Live audio transcription tests. Must use `InstanceConfig.defaultConfigs`
  /// (`agentPlatform_v1beta_global` + `googleAI_v1beta`), because `us-central1` closes with `1008`.
  private static let transcribeLiveArguments = InstanceConfig.defaultConfigs.map { config in
    (config, ModelNames.gemini3_5_TranscribeLive)
  }

  /// Arguments for Live speech-to-speech translation tests. Must use
  /// `InstanceConfig.defaultConfigs` (`agentPlatform_v1beta_global` + `googleAI_v1beta`), because
  /// `us-central1` closes with `1011`.
  private static let liveTranslateArguments = InstanceConfig.defaultConfigs.map { config in
    (config, ModelNames.gemini3_5_LiveTranslatePreview)
  }

  private let oneSecondInNanoseconds = UInt64(1e+9)
  private let tools: [GenerativeModel.Tool] = [
    .functionDeclarations([
      FunctionDeclaration(
        name: "getLastName",
        description: "Gets the last name of a person.",
        parameters: [
          "firstName": .string(
            description: "The first name of the person to lookup."
          ),
        ]
      ),
    ]),
  ]
  private let nonBlockingTools: [GenerativeModel.Tool] = [
    .functionDeclarations([
      FunctionDeclaration(
        name: "getLastName",
        description: "Gets the last name of a person.",
        parameters: [
          "firstName": .string(
            description: "The first name of the person to lookup."
          ),
        ],
        behavior: .nonBlocking
      ),
    ]),
  ]
  private let generationConfig = LiveGenerationConfig(
    responseModalities: [.audio],
    outputAudioTranscription: AudioTranscriptionConfig()
  )

  private let sessionResumptionGenerationConfig = LiveGenerationConfig(
    responseModalities: [.audio],
    outputAudioTranscription: AudioTranscriptionConfig(),
    // context window with the minimum values, just to ensure it doesn't cause any issues
    // when resuming sessions
    contextWindowCompression: ContextWindowCompressionConfig(
      triggerTokens: 5000,
      slidingWindow: SlidingWindow(
        targetTokens: 1000,
      )
    )
  )

  private enum SystemInstructions {
    static let yesOrNo = ModelContent(
      role: "system",
      parts: """
      You can only respond with "yes" or "no".
      """.trimmingCharacters(in: .whitespacesAndNewlines)
    )

    static let nameTracker = ModelContent(
      role: "system",
      parts: """
      You are a name tracker. By default, the name is "Michael". When told a different name, \
      replace the old name with the new one, and keep track of it. When asked for the name, only \
      respond with the newest name. For any other message, do not respond with anything. \
      Furthermore, do not respond to this message either.
      """.trimmingCharacters(in: .whitespacesAndNewlines)
    )

    static let helloGoodbye = ModelContent(
      role: "system",
      parts: """
      When you hear "Hello" say "Goodbye". If you hear anything else, say "The audio file is \
      broken".
      """.trimmingCharacters(in: .whitespacesAndNewlines)
    )

    static let helloCount = ModelContent(
      role: "system",
      parts: """
      Tell me how many times you hear "Hello" (not including these instructions). Only respond with \
      the number, nothing else. If you hear anything else, say "The audio file is broken".
      """.trimmingCharacters(in: .whitespacesAndNewlines)
    )

    static let lastNames = ModelContent(
      role: "system",
      parts: """
      When you receive a message, if the message is a single word, assume it's the first name of a \
      person, and call the getLastName tool to get the last name of said person. Once you get the \
      response, say the response.
      """.trimmingCharacters(in: .whitespacesAndNewlines)
    )

    static let animalInVideo = ModelContent(
      role: "system",
      parts: """
      Send a one word response of what ANIMAL is in the video. \
      If you don't receive a video, send "Test is broken, I didn't receive a video.".
      """.trimmingCharacters(in: .whitespacesAndNewlines)
    )
  }

  @Test(arguments: arguments)
  func sendAudioRealtime_receiveAudioOutputTranscripts(_ config: InstanceConfig,
                                                       modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: generationConfig,
      systemInstruction: SystemInstructions.helloGoodbye
    )

    let session = try await model.connect()

    let audioFile = try #require(
      NSDataAsset(name: "hello"), "Missing audio file 'hello.wav' in Assets"
    )
    await session.sendAudioRealtime(audioFile.data)
    // The model can't infer that we're done speaking until we send null bytes
    await session.sendAudioRealtime(Data(repeating: 0, count: audioFile.data.count))

    let text = try #require(
      try await session.tryCollectNextValidAudioOutputTranscript(),
      "Model did not respond in time with a non empty response"
    )

    await session.close()
    let modelResponse = text
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: .punctuationCharacters)
      .lowercased()

    #expect(modelResponse == "goodbye")
  }

  @Test(arguments: arguments)
  func sendVideoRealtime_receiveAudioOutputTranscripts(_ config: InstanceConfig,
                                                       modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: generationConfig,
      systemInstruction: SystemInstructions.animalInVideo
    )

    let session = try await model.connect()
    guard let videoFile = NSDataAsset(name: "cat") else {
      Issue.record("Missing video file 'cat' in Assets")
      return
    }

    let frames = try await videoFile.videoFrames()
    for frame in frames {
      await session.sendVideoRealtime(frame, mimeType: "image/png")
    }

    // the model doesn't respond unless we send some audio too
    // vertex also responds if you send text, but google ai doesn't
    // (they both respond with audio though)
    guard let audioFile = NSDataAsset(name: "hello") else {
      Issue.record("Missing audio file 'hello.wav' in Assets")
      return
    }
    await session.sendAudioRealtime(audioFile.data)
    await session.sendAudioRealtime(Data(repeating: 0, count: audioFile.data.count))

    let text = try #require(
      try await session.tryCollectNextValidAudioOutputTranscript(),
      "Model did not respond in time with a non empty response"
    )

    await session.close()
    let modelResponse = text
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: .punctuationCharacters)
      .lowercased()

    // model response varies
    #expect(["kitten", "cat", "kitty"].contains(modelResponse))
  }

  @Test(arguments: arguments)
  func realtime_functionCalling(_ config: InstanceConfig, modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: generationConfig,
      tools: tools,
      systemInstruction: SystemInstructions.lastNames
    )

    let session = try await model.connect()
    await session.sendTextRealtime("Alex")

    guard let toolCall = try await session.collectNextToolCall() else {
      return
    }

    let functionCalls = try #require(toolCall.functionCalls)

    #expect(functionCalls.count == 1)
    let functionCall = try #require(functionCalls.first)

    #expect(functionCall.name == "getLastName")
    guard let response = getLastName(args: functionCall.args) else {
      return
    }
    await session.sendFunctionResponses([
      FunctionResponsePart(
        name: functionCall.name,
        response: ["lastName": .string(response)],
        functionId: functionCall.functionId
      ),
    ])
    let text = try #require(
      try await session.tryCollectNextValidAudioOutputTranscript(),
      "Model did not respond in time with a non empty response"
    )

    await session.close()
    let modelResponse = text
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: .punctuationCharacters)
      .lowercased()

    #expect(modelResponse == "smith")
  }

  @Test(arguments: arguments)
  func realtime_manual_sessionResumption(_ config: InstanceConfig, modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: sessionResumptionGenerationConfig,
      systemInstruction: SystemInstructions.nameTracker
    )

    var session = try await model.connect(
      sessionResumption: SessionResumptionConfig()
    )

    await session.sendTextRealtime("My name is Alex.")

    guard let newHandle = try await session.collectNextSessionHandle() else {
      return
    }

    session = try await model.connect(
      sessionResumption: SessionResumptionConfig(handle: newHandle)
    )

    await session.sendTextRealtime("What is my name?")

    let text = try #require(
      try await session.tryCollectNextValidAudioOutputTranscript(),
      "Model did not respond in time with a non empty response"
    )

    await session.close()
    let modelResponse = text
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: .punctuationCharacters)
      .lowercased()

    #expect(modelResponse == "alex")
  }

  @Test(arguments: arguments)
  // baseline test to ensure the model isn't retaining context automatically; which would invalidate
  // our other sessionResumption tests
  func realtime_sessionResumption_disabled(_ config: InstanceConfig,
                                           modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: sessionResumptionGenerationConfig,
      systemInstruction: SystemInstructions.nameTracker
    )

    var session = try await model.connect(
      sessionResumption: SessionResumptionConfig()
    )

    await session.sendTextRealtime("My name is Alex.")

    // re-connect without specifying the new handle (so it should be a new session)
    session = try await model.connect(
      sessionResumption: SessionResumptionConfig()
    )

    await session.sendTextRealtime("What is my name?")

    let text = try #require(
      try await session.tryCollectNextValidAudioOutputTranscript(),
      "Model did not respond in time with a non empty response"
    )

    await session.close()
    let modelResponse = text
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: .punctuationCharacters)
      .lowercased()

    // the default name per the system instructions
    #expect(modelResponse == "michael")
  }

  @Test(arguments: arguments)
  func realtime_resumeSession(_ config: InstanceConfig, modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: sessionResumptionGenerationConfig,
      systemInstruction: SystemInstructions.nameTracker
    )

    let session = try await model.connect(
      sessionResumption: SessionResumptionConfig()
    )

    await session.sendTextRealtime("My name is Alex.")

    guard let newHandle = try await session.collectNextSessionHandle() else {
      return
    }

    await session.close()
    try await session.resumeSession(sessionResumption: SessionResumptionConfig(handle: newHandle))

    await session.sendTextRealtime("What is my name?")

    let text = try #require(
      try await session.tryCollectNextValidAudioOutputTranscript(),
      "Model did not respond in time with a non empty response"
    )

    await session.close()
    let modelResponse = text
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: .punctuationCharacters)
      .lowercased()

    #expect(modelResponse == "alex")
  }

  @Test(
    arguments: arguments.filter {
      // TODO: (b/450982184) Remove when Vertex AI adds support for Function IDs and Cancellation
      switch $0.0.apiConfig.service {
      case .googleAI:
        true
      case .agentPlatform:
        false
      }
    }
  )
  func realtime_functionCalling_cancellation(_ config: InstanceConfig,
                                             modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: generationConfig,
      tools: tools,
      systemInstruction: SystemInstructions.lastNames
    )

    let session = try await model.connect()
    await session.sendTextRealtime("Alex")

    guard let toolCall = try await session.collectNextToolCall() else {
      return
    }

    let functionCalls = try #require(toolCall.functionCalls)

    #expect(functionCalls.count == 1)
    let functionCall = try #require(functionCalls.first)
    let id = try #require(functionCall.functionId)

    await session.sendTextRealtime("Actually, I don't care about the last name of Alex anymore.")

    for try await cancellation in session.responsesOf(LiveServerToolCallCancellation.self) {
      #expect(cancellation.ids == [id])
      break
    }

    await session.close()
  }

  @Test(arguments: arguments.filter { !$0.0.useLimitedUseAppCheckTokens })
  // Getting a limited use token adds too much of an overhead; we can't interrupt the model in time
  func realtime_interruption(_ config: InstanceConfig, modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: generationConfig
    )

    let audioFile = try #require(
      NSDataAsset(name: "hello"), "Missing audio file 'hello.wav' in Assets"
    )

    try await retry(times: 3, delayInSeconds: 2.0) {
      let session = try await model.connect()
      await session.sendAudioRealtime(audioFile.data)
      await session.sendAudioRealtime(Data(repeating: 0, count: audioFile.data.count))

      // Wait a second to allow the model to start generating (and cause a proper interruption)
      try await Task.sleep(nanoseconds: oneSecondInNanoseconds)
      await session.sendAudioRealtime(audioFile.data)
      await session.sendAudioRealtime(Data(repeating: 0, count: audioFile.data.count))

      for try await content in session.responsesOf(LiveServerContent.self) {
        if content.wasInterrupted {
          break
        }

        if content.isTurnComplete {
          throw NoInterruptionError()
        }
      }
    }
  }

  @Test(arguments: arguments)
  func incremental_works(_ config: InstanceConfig, modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: generationConfig,
      systemInstruction: SystemInstructions.yesOrNo
    )

    let session = try await model.connect()
    await session.sendContent("Does five plus")
    await session.sendContent(" five equal ten?", turnComplete: true)

    let text = try #require(
      try await session.tryCollectNextValidAudioOutputTranscript(),
      "Model did not respond in time with a non empty response"
    )

    await session.close()
    let modelResponse = text
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: .punctuationCharacters)
      .lowercased()

    #expect(modelResponse == "yes")
  }

  @Test(arguments: arguments)
  func realtime_speechConfig(_ config: InstanceConfig, modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: LiveGenerationConfig(
        responseModalities: [.audio],
        speech: SpeechConfig(voiceName: "Charon", languageCode: "en-US"),
        outputAudioTranscription: AudioTranscriptionConfig(),
      ),
      systemInstruction: SystemInstructions.yesOrNo
    )

    let session = try await model.connect()

    await session.sendTextRealtime("does five plus five equal ten?")

    let text = try #require(
      try await session.tryCollectNextValidAudioOutputTranscript(),
      "Model did not respond in time with a non empty response"
    )

    await session.close()
    let modelResponse = text
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: .punctuationCharacters)
      .lowercased()

    #expect(modelResponse == "yes")
  }

  private func getLastName(args: JSONObject) -> String? {
    guard case let .string(firstName) = args["firstName"] else {
      Issue.record("Missing 'firstName' argument: \(String(describing: args))")
      return nil
    }

    guard let lastName = lookupLastName(args: args) else {
      Issue.record("Unsupported 'firstName': \(firstName)")
      return nil
    }

    return lastName
  }

  @Test(arguments: arguments)
  func realtime_automaticActivityDetection_disabled(_ config: InstanceConfig,
                                                    modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: LiveGenerationConfig(
        responseModalities: [.audio],
        outputAudioTranscription: AudioTranscriptionConfig(),
        realtimeInputConfig: RealtimeInputConfig(
          automaticActivityDetection: ActivityDetectionConfig.disabled()
        )
      ),
      systemInstruction: SystemInstructions.helloCount
    )

    let session = try await model.connect()

    let audioFile = try #require(
      NSDataAsset(name: "hello"), "Missing audio file 'hello.wav' in Assets"
    )
    let silentData = generateRawPCMSilence(duration: 1)

    await session.sendStartActivityRealtime()

    await session.sendAudioRealtime(audioFile.data)
    await session.sendAudioRealtime(silentData)

    try await Task.sleep(nanoseconds: oneSecondInNanoseconds)

    await session.sendAudioRealtime(audioFile.data)
    await session.sendAudioRealtime(silentData)

    await session.sendStopActivityRealtime()

    let text = try #require(
      try await session.tryCollectNextValidAudioOutputTranscript(),
      "Model did not respond in time with a non empty response"
    )

    await session.close()
    let modelResponse = text
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: .punctuationCharacters)
      .lowercased()

    #expect(modelResponse == "2")
  }

  @Test(arguments: arguments)
  func realtime_automaticActivityDetection_enabled(_ config: InstanceConfig,
                                                   modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: LiveGenerationConfig(
        responseModalities: [.audio],
        outputAudioTranscription: AudioTranscriptionConfig(),
        realtimeInputConfig: RealtimeInputConfig(
          automaticActivityDetection: ActivityDetectionConfig(
            silenceDuration: 0.1,
          ),
          activityHandling: .noInterrupt
        )
      ),
      systemInstruction: SystemInstructions.helloCount
    )

    let session = try await model.connect()

    let audioFile = try #require(
      NSDataAsset(name: "hello"), "Missing audio file 'hello.wav' in Assets"
    )

    let silentData = generateRawPCMSilence(duration: 1)

    await session.sendAudioRealtime(audioFile.data)
    await session.sendAudioRealtime(silentData)

    try await Task.sleep(nanoseconds: oneSecondInNanoseconds)

    await session.sendAudioRealtime(audioFile.data)
    await session.sendAudioRealtime(silentData)

    let text = try #require(
      try await session.tryCollectNextValidAudioOutputTranscript(),
      "Model did not respond in time with a non empty response"
    )

    await session.close()
    let modelResponse = text
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: .punctuationCharacters)
      .lowercased()

    #expect(modelResponse == "1")
  }

  @Test(arguments: gemini3_8LiveArguments)
  func realtime_voiceActivity(_ config: InstanceConfig, modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: generationConfig,
      systemInstruction: SystemInstructions.helloGoodbye
    )

    let session = try await model.connect()

    let audioFile = try #require(
      NSDataAsset(name: "hello"), "Missing audio file 'hello.wav' in Assets"
    )
    await session.sendAudioRealtime(audioFile.data)
    // Automatic activity detection only signals the end of speech after enough silence; with the
    // default configuration, Gemini 3.x Live models require more than one second of it.
    await session.sendAudioRealtime(generateRawPCMSilence(duration: 3))

    let turn = try #require(
      try await session.tryCollectNextTurnWithVoiceActivity(),
      "Model did not respond in time with a non empty response"
    )

    await session.close()

    // The server should signal both the start and the end of the user's speech.
    let receivedTypes = turn.voiceActivities.map(\.type)
    let activityStart = try #require(
      turn.voiceActivities.first { $0.type == .start },
      "Missing ACTIVITY_START voice activity; received: \(receivedTypes)"
    )
    let activityEnd = try #require(
      turn.voiceActivities.first { $0.type == .end },
      "Missing ACTIVITY_END voice activity; received: \(receivedTypes)"
    )
    #expect(activityStart.audioOffset >= 0)
    #expect(activityEnd.audioOffset >= activityStart.audioOffset)

    // Voice activity messages must not terminate the `responses` stream; the model's response to
    // the audio should still be received after them.
    let modelResponse = turn.transcript
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: .punctuationCharacters)
      .lowercased()

    #expect(modelResponse == "goodbye")
  }

  @Test(arguments: arguments)
  func releasedSession_isClosed(_ config: InstanceConfig, modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: generationConfig
    )

    // Keep only `responses`; the session is released at the end of the `do` scope. This
    // deliberately doesn't call `close()`, because releasing the session should close it.
    let responses: AsyncThrowingStream<LiveServerMessage, Error>
    do {
      let session = try await model.connect()
      responses = session.responses
    }

    // The `responses` stream only finishes once the session's connection has been torn down.
    let didFinish: Void? = try await withTimeout(seconds: 5) {
      for try await _ in responses {}
    }
    #expect(didFinish != nil, "The responses stream did not finish after the session was released")
  }

  @Test(arguments: gemini3_8LiveArguments)
  func realtime_nonBlockingFunctionCalling(_ config: InstanceConfig,
                                           modelName: String) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: generationConfig,
      tools: nonBlockingTools,
      systemInstruction: SystemInstructions.lastNames
    )

    let result = try await retry(times: 3, delayInSeconds: 2.0) {
      let session = try await model.connect()
      do {
        await session.sendTextRealtime("Alex")
        let interactionResult = try await session.completeLastNameToolInteraction(
          scheduling: .whenIdle,
          expectIdleInteractionStatus: false,
          timeout: 20.0
        )
        try validateToolInteraction(
          interactionResult,
          requireIdleStatus: false,
          requireInProgressStatus: false,
          requireThoughtsTokens: false
        )
        await session.close()
        return interactionResult
      } catch {
        await session.close()
        throw error
      }
    }

    #expect(
      result.postToolTranscript.lowercased().contains("smith"),
      "statuses: \(result.observedStatuses), maxThoughtsTokenCount: \(result.maxThoughtsTokenCount)"
    )
    if let finalStatus = result.finalStatus {
      #expect(finalStatus == .idle, "statuses: \(result.observedStatuses)")
    }
  }

  @Test(arguments: extendedThinkingArguments)
  func realtime_extendedThinking_reachesIdle(_ config: InstanceConfig,
                                             modelName: String) async throws {
    let extendedThinkingConfig = LiveGenerationConfig(
      responseModalities: [.audio],
      outputAudioTranscription: AudioTranscriptionConfig(),
      thinkingConfig: ThinkingConfig(thinkingLevel: .low, includeThoughts: true)
    )
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: extendedThinkingConfig,
      tools: nonBlockingTools,
      systemInstruction: SystemInstructions.lastNames
    )

    let result = try await retry(times: 3, delayInSeconds: 2.0) {
      let session = try await model.connect()
      do {
        await session.sendTextRealtime("Alex")
        let interactionResult = try await session.completeLastNameToolInteraction(
          scheduling: nil,
          expectIdleInteractionStatus: true,
          timeout: 30.0
        )
        try validateToolInteraction(
          interactionResult,
          requireIdleStatus: true,
          requireInProgressStatus: true,
          requireThoughtsTokens: true
        )
        await session.close()
        return interactionResult
      } catch {
        await session.close()
        throw error
      }
    }

    #expect(
      result.finalStatus == .idle,
      "statuses: \(result.observedStatuses), maxThoughtsTokenCount: \(result.maxThoughtsTokenCount)"
    )
    #expect(
      result.observedStatuses.contains(.inProgress),
      "statuses: \(result.observedStatuses)"
    )
    #expect(
      result.maxThoughtsTokenCount > 0,
      "statuses: \(result.observedStatuses), maxThoughtsTokenCount: \(result.maxThoughtsTokenCount)"
    )
    #expect(
      result.postToolTranscript.lowercased().contains("smith"),
      "statuses: \(result.observedStatuses), maxThoughtsTokenCount: \(result.maxThoughtsTokenCount)"
    )
  }

  @Test(arguments: transcribeLiveArguments)
  func `realtime audio transcription finalizes input transcript on stream end`(
    _ config: InstanceConfig,
    modelName: String
  ) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: LiveGenerationConfig(
        inputAudioTranscription: AudioTranscriptionConfig(
          languageCodes: [],
          customVocabulary: []
        )
      )
    )
    let audioFile = try #require(
      NSDataAsset(name: "hello"), "Missing audio file 'hello.wav' in Assets"
    )
    let session = try await model.connect()

    let result: LiveInputTranscriptionResult
    do {
      await session.sendAudioRealtime(audioFile.data)
      await session.sendAudioStreamEndRealtime()
      result = try await session.collectFinalizedInputTranscription(timeout: 15.0)
      await session.close()
    } catch {
      await session.close()
      throw error
    }

    let trimmedText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(!trimmedText.isEmpty)
    #expect(trimmedText.lowercased().contains("hello"))
    let languageCode = try #require(result.languageCode)
    #expect(!languageCode.isEmpty)
  }

  @Test(arguments: liveTranslateArguments)
  func `realtime speech-to-speech translation returns audio and output transcript`(
    _ config: InstanceConfig,
    modelName: String
  ) async throws {
    let model = FirebaseAI.componentInstance(config).liveModel(
      modelName: modelName,
      generationConfig: LiveGenerationConfig(
        responseModalities: [.audio],
        inputAudioTranscription: AudioTranscriptionConfig(),
        outputAudioTranscription: AudioTranscriptionConfig(),
        translationConfig: TranslationConfig(
          targetLanguageCode: "es-US",
          echoTargetLanguage: false
        )
      )
    )
    let audioFile = try #require(
      NSDataAsset(name: "hello"), "Missing audio file 'hello.wav' in Assets"
    )
    let session = try await model.connect()

    let result: LiveTranslationResult
    do {
      await session.sendAudioRealtime(audioFile.data)
      await session.sendAudioStreamEndRealtime()
      result = try await session.collectTranslationResponse(timeout: 20.0)
      await session.close()
    } catch {
      await session.close()
      throw error
    }

    #expect(result.audioByteCount > 0)
    #expect(!result.outputTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    let languageCode = try #require(result.outputLanguageCode)
    #expect(!languageCode.isEmpty)
  }
}

private extension LiveSession {
  /// Collects the next non empty audio output transcript that the model sends, returning nil if it
  /// takes longer than the timeout.
  ///
  /// Basically the same as ``collectNextAudioOutputTranscript``, but this method will timeout if it
  /// takes too long, and
  /// will make sure you don't get an empty intermediary response back.
  func tryCollectNextValidAudioOutputTranscript(timeout: TimeInterval = 5.0) async throws
    -> String? {
    let response = try await withTimeout(seconds: timeout) {
      var text = ""
      for try await content in self.responsesOf(LiveServerContent.self) {
        text += content.outputAudioText()
        if content.isTurnComplete {
          if !text.isEmpty {
            break
          }
        }
      }
      return text
    }

    // if the model terminated early, we could get an empty string back
    guard let response, !response.isEmpty else {
      return nil
    }

    return response
  }

  /// Collects the audio output transcripts that the model sends for the next turn.
  ///
  /// Will listen for `LiveServerContent` messages from the model,
  /// incrementally keeping track of any `LiveAudioTranscription`s it sends.
  /// Once the model signals that its turn is complete, the function will return
  /// a string concatenated of all the `LiveAudioTranscription`s.
  func collectNextAudioOutputTranscript() async throws -> String {
    var text = ""

    for try await content in responsesOf(LiveServerContent.self) {
      text += content.outputAudioText()

      if content.isTurnComplete {
        break
      }
    }

    return text
  }

  /// Collects the voice activity signals and the audio output transcript that the model sends for
  /// the next turn, returning `nil` if it takes longer than the timeout.
  ///
  /// Similar to ``tryCollectNextValidAudioOutputTranscript``, this will make sure that you don't
  /// get an empty intermediary response back.
  func tryCollectNextTurnWithVoiceActivity(timeout: TimeInterval = 10.0) async throws
    -> TurnWithVoiceActivity? {
    let turn = try await withTimeout(seconds: timeout) {
      var turn = TurnWithVoiceActivity()
      for try await content in self.responsesOf(LiveServerContent.self) {
        if let voiceActivity = content.voiceActivity {
          turn.voiceActivities.append(voiceActivity)
        }
        turn.transcript += content.outputAudioText()
        if content.isTurnComplete, !turn.transcript.isEmpty {
          return turn
        }
      }
      return turn
    }

    // if the model terminated early, we could get an empty transcript back
    guard let turn, !turn.transcript.isEmpty else {
      return nil
    }

    return turn
  }

  /// Collects the next session handle via the `LiveSessionResumptionUpdate` message.
  ///
  /// A handle will only be yielded if the the server marks the session as resumable, and a new
  /// handle is actually provided in the message.
  func collectNextSessionHandle() async throws -> String? {
    for try await update in responsesOf(LiveSessionResumptionUpdate.self) {
      guard let handle = update.newHandle, update.resumable else {
        continue
      }
      return handle
    }

    return nil
  }

  /// Waits for the next `LiveServerToolCall` message from the model, and will return it.
  ///
  /// If the model instead sends `LiveServerContent`, the function will attempt to keep track of
  /// any messages it sends (either via `LiveAudioTranscription` or `TextPart`), and will
  /// record an issue describing the message.
  ///
  /// This is useful when testing function calling, as sometimes the model sends an error message,
  /// does something unexpected, or will attempt to get clarification. Logging the message (instead
  /// of just timing out), allows us to more easily debug such situations.
  func collectNextToolCall() async throws -> LiveServerToolCall? {
    var error = ""
    for try await response in responses {
      switch response.payload {
      case let .toolCall(toolCall):
        return toolCall
      case let .content(content):
        error += content.outputAudioText()

        if content.isTurnComplete {
          Issue.record("The model didn't send a tool call. Text received: \(error)")
          return nil
        }
      default:
        continue
      }
    }
    Issue.record("Failed to receive any responses")
    return nil
  }

  /// Completes a single non-blocking `getLastName` tool interaction and waits for post-tool
  /// completion within `timeout`.
  func completeLastNameToolInteraction(scheduling: FunctionResponseScheduling?,
                                       expectIdleInteractionStatus: Bool,
                                       timeout: TimeInterval) async throws
    -> ToolInteractionResult {
    let diagnostics = InteractionDiagnostics()
    let result = try await withTimeout(seconds: timeout) {
      for try await response in self.responses {
        if let thoughtsTokenCount = response.usageMetadata?.thoughtsTokenCount {
          await diagnostics.recordThoughtsTokenCount(thoughtsTokenCount)
        }
        switch response.payload {
        case let .toolCall(toolCall):
          let functionCalls = toolCall.functionCalls ?? []
          let snapshot = await diagnostics.snapshot()
          guard !functionCalls.isEmpty else {
            throw LiveIntegrationError.emptyToolCall(transcript: snapshot.combinedTranscript)
          }
          let responses = try functionCalls.map { functionCall in
            guard functionCall.name == "getLastName",
                  let lastName = lookupLastName(args: functionCall.args) else {
              throw LiveIntegrationError.unexpectedToolCall(
                name: functionCall.name,
                args: String(describing: functionCall.args)
              )
            }
            return FunctionResponsePart(
              name: functionCall.name,
              response: ["lastName": .string(lastName)],
              functionId: functionCall.functionId,
              scheduling: scheduling
            )
          }
          await self.sendFunctionResponses(responses)
          await diagnostics.markToolResponseSent()
        case let .toolCallCancellation(cancellation):
          let snapshot = await diagnostics.snapshot()
          throw LiveIntegrationError.toolCallCancelled(
            ids: cancellation.ids ?? [],
            transcript: snapshot.combinedTranscript
          )
        case let .content(content):
          let snapshot = await diagnostics.recordContent(
            status: content.interactionStatus,
            isTurnComplete: content.isTurnComplete,
            transcriptChunk: content.outputAudioText()
          )
          if !snapshot.didSendToolResponse, content.interactionStatus == .idle {
            throw LiveIntegrationError.missingToolCall(transcript: snapshot.combinedTranscript)
          }
          if snapshot.didSendToolResponse,
             snapshot.postToolTranscript.lowercased().contains("smith") {
            let hasTerminalSignal = expectIdleInteractionStatus
              ? snapshot.didReachIdle
              : (snapshot.didReachIdle || snapshot.didCompleteTurn)
            if hasTerminalSignal {
              return ToolInteractionResult(
                finalStatus: snapshot.finalStatus,
                observedStatuses: snapshot.observedStatuses,
                maxThoughtsTokenCount: snapshot.maxThoughtsTokenCount,
                postToolTranscript: snapshot.postToolTranscript
              )
            }
          }
        default:
          continue
        }
      }

      let snapshot = await diagnostics.snapshot()
      throw LiveIntegrationError.streamEndedBeforeCompletion(snapshot: snapshot)
    }

    guard let result else {
      let snapshot = await diagnostics.snapshot()
      throw LiveIntegrationError.timedOut(seconds: timeout, snapshot: snapshot)
    }
    return result
  }

  /// Collects finalized input audio transcription text and detected language code within `timeout`.
  func collectFinalizedInputTranscription(timeout: TimeInterval) async throws
    -> LiveInputTranscriptionResult {
    let collector = InputTranscriptionCollector()
    let completed = try await withTimeout(seconds: timeout) {
      for try await content in self.responsesOf(LiveServerContent.self) {
        let snapshot = await collector.record(content.inputAudioTranscription)
        if content.isTurnComplete, !snapshot.text.isEmpty {
          return snapshot
        }
      }
      return await collector.snapshot()
    }
    if let completed {
      return completed
    }
    return await collector.snapshot()
  }

  /// Collects translated audio output bytes and output audio transcription within `timeout`.
  func collectTranslationResponse(timeout: TimeInterval) async throws -> LiveTranslationResult {
    let collector = TranslationCollector()
    let completed = try await withTimeout(seconds: timeout) {
      for try await content in self.responsesOf(LiveServerContent.self) {
        let audioBytes = (content.modelTurn?.parts ?? []).reduce(0) { total, part in
          guard let inlinePart = part as? InlineDataPart,
                inlinePart.mimeType.hasPrefix("audio/") else {
            return total
          }
          return total + inlinePart.data.count
        }
        let snapshot = await collector.record(
          audioBytes: audioBytes,
          outputTranscription: content.outputAudioTranscription
        )
        if content.isTurnComplete, snapshot.audioByteCount > 0, !snapshot.outputTranscript.isEmpty {
          return snapshot
        }
      }
      return await collector.snapshot()
    }
    if let completed {
      return completed
    }
    return await collector.snapshot()
  }

  /// Filters responses from the model to a certain type.
  ///
  /// Useful when you only expect (or care about) certain types.
  ///
  /// ```swift
  /// for try await content in session.responsesOf(LiveServerContent.self) {
  ///   // ...
  /// }
  /// ```
  ///
  /// Is the equivalent to manually doing:
  /// ```swift
  /// for try await response in session.responses {
  ///   if case let .content(content) = response.payload {
  ///     // ...
  ///   }
  /// }
  /// ```
  func responsesOf<T>(_: T.Type) -> AsyncCompactMapSequence<AsyncThrowingStream<
    LiveServerMessage,
    any Error
  >, T> {
    responses.compactMap { response in
      switch response.payload {
      case let .content(content):
        if let casted = content as? T {
          return casted
        }
      case let .toolCall(toolCall):
        if let casted = toolCall as? T {
          return casted
        }
      case let .toolCallCancellation(cancellation):
        if let casted = cancellation as? T {
          return casted
        }
      case let .sessionResumptionUpdate(update):
        if let casted = update as? T {
          return casted
        }
      case let .goingAwayNotice(goingAway):
        if let casted = goingAway as? T {
          return casted
        }
      }
      return nil
    }
  }
}

private struct NoInterruptionError: Error,
  CustomStringConvertible {
  var description: String { "The model never sent an interrupted message." }
}

private struct ToolInteractionResult: Sendable {
  let finalStatus: InteractionStatus?
  let observedStatuses: [InteractionStatus]
  let maxThoughtsTokenCount: Int
  let postToolTranscript: String
}

private actor InteractionDiagnostics {
  struct Snapshot: Sendable {
    let didSendToolResponse: Bool
    let didReachIdle: Bool
    let didCompleteTurn: Bool
    let finalStatus: InteractionStatus?
    let observedStatuses: [InteractionStatus]
    let maxThoughtsTokenCount: Int
    let preToolTranscript: String
    let postToolTranscript: String

    var combinedTranscript: String { preToolTranscript + postToolTranscript }

    var summary: String {
      "(didSendToolResponse: \(didSendToolResponse), didReachIdle: \(didReachIdle), " +
        "didCompleteTurn: \(didCompleteTurn), finalStatus: \(String(describing: finalStatus)), " +
        "statuses: \(observedStatuses), maxThoughtsTokenCount: \(maxThoughtsTokenCount)). " +
        "Pre-tool transcript: \(preToolTranscript). Post-tool transcript: \(postToolTranscript)"
    }
  }

  private var didSendToolResponse = false
  private var didReachIdle = false
  private var didCompleteTurn = false
  private var finalStatus: InteractionStatus?
  private var observedStatuses: [InteractionStatus] = []
  private var maxThoughtsTokenCount = 0
  private var preToolTranscript = ""
  private var postToolTranscript = ""

  func markToolResponseSent() {
    didSendToolResponse = true
    didReachIdle = false
    didCompleteTurn = false
    finalStatus = nil
  }

  func recordThoughtsTokenCount(_ count: Int) {
    maxThoughtsTokenCount = max(maxThoughtsTokenCount, count)
  }

  func recordContent(status: InteractionStatus?,
                     isTurnComplete: Bool,
                     transcriptChunk: String) -> Snapshot {
    if let status {
      observedStatuses.append(status)
    }
    if didSendToolResponse {
      postToolTranscript += transcriptChunk
      if let status {
        finalStatus = status
      }
      if status == .inProgress {
        didReachIdle = false
        didCompleteTurn = false
      } else {
        if status == .idle {
          didReachIdle = true
        }
        if isTurnComplete, finalStatus != .inProgress {
          didCompleteTurn = true
        }
      }
    } else {
      preToolTranscript += transcriptChunk
    }
    return snapshot()
  }

  func snapshot() -> Snapshot {
    Snapshot(
      didSendToolResponse: didSendToolResponse,
      didReachIdle: didReachIdle,
      didCompleteTurn: didCompleteTurn,
      finalStatus: finalStatus,
      observedStatuses: observedStatuses,
      maxThoughtsTokenCount: maxThoughtsTokenCount,
      preToolTranscript: preToolTranscript,
      postToolTranscript: postToolTranscript
    )
  }
}

private enum LiveIntegrationError: Error, CustomStringConvertible {
  case emptyToolCall(transcript: String)
  case missingToolCall(transcript: String)
  case unexpectedToolCall(name: String, args: String)
  case toolCallCancelled(ids: [String], transcript: String)
  case unexpectedResult(reason: String, result: ToolInteractionResult)
  case streamEndedBeforeCompletion(snapshot: InteractionDiagnostics.Snapshot)
  case timedOut(seconds: TimeInterval, snapshot: InteractionDiagnostics.Snapshot)

  var description: String {
    switch self {
    case let .emptyToolCall(transcript):
      return "Received a toolCall message with no function calls. Transcript: \(transcript)"
    case let .missingToolCall(transcript):
      return "The model reached idle without sending a tool call. Transcript: \(transcript)"
    case let .unexpectedToolCall(name, args):
      return "Unexpected tool call '\(name)' with args: \(args)"
    case let .toolCallCancelled(ids, transcript):
      return "Tool call cancelled (ids: \(ids)). Transcript: \(transcript)"
    case let .unexpectedResult(reason, result):
      return "\(reason) (finalStatus: \(String(describing: result.finalStatus)), " +
        "statuses: \(result.observedStatuses), " +
        "maxThoughtsTokenCount: \(result.maxThoughtsTokenCount), " +
        "postToolTranscript: \(result.postToolTranscript))"
    case let .streamEndedBeforeCompletion(snapshot):
      return "Stream ended before completion \(snapshot.summary)"
    case let .timedOut(seconds, snapshot):
      return "Timed out after \(seconds)s waiting for tool interaction completion " +
        "\(snapshot.summary)"
    }
  }
}

private func validateToolInteraction(_ result: ToolInteractionResult,
                                     requireIdleStatus: Bool,
                                     requireInProgressStatus: Bool,
                                     requireThoughtsTokens: Bool) throws {
  if !result.postToolTranscript.lowercased().contains("smith") {
    throw LiveIntegrationError.unexpectedResult(
      reason: "Expected post-tool transcript to contain 'smith'.",
      result: result
    )
  }
  if requireIdleStatus {
    if result.finalStatus != .idle {
      throw LiveIntegrationError.unexpectedResult(
        reason: "Expected final status to be idle.",
        result: result
      )
    }
  } else if let finalStatus = result.finalStatus, finalStatus != .idle {
    throw LiveIntegrationError.unexpectedResult(
      reason: "Expected final status to be idle or nil.",
      result: result
    )
  }
  if requireInProgressStatus, !result.observedStatuses.contains(.inProgress) {
    throw LiveIntegrationError.unexpectedResult(
      reason: "Expected observed statuses to contain inProgress.",
      result: result
    )
  }
  if requireThoughtsTokens, result.maxThoughtsTokenCount <= 0 {
    throw LiveIntegrationError.unexpectedResult(
      reason: "Expected maxThoughtsTokenCount to be greater than zero.",
      result: result
    )
  }
}

private func lookupLastName(args: JSONObject) -> String? {
  guard case let .string(firstName) = args["firstName"] else {
    return nil
  }
  switch firstName {
  case "Alex": return "Smith"
  case "Bob": return "Johnson"
  default: return nil
  }
}

/// The voice activity signals and the audio output transcript that the model sent for a turn.
private struct TurnWithVoiceActivity: Sendable {
  var voiceActivities = [LiveServerVoiceActivity]()
  var transcript = ""
}

private struct LiveInputTranscriptionResult: Sendable {
  let text: String
  let languageCode: String?
}

private actor InputTranscriptionCollector {
  private var text = ""
  private var languageCode: String?

  func record(_ transcription: LiveAudioTranscription?) -> LiveInputTranscriptionResult {
    if let chunk = transcription?.text {
      text += chunk
    }
    if let detectedLanguage = transcription?.languageCode, !detectedLanguage.isEmpty {
      languageCode = detectedLanguage
    }
    return snapshot()
  }

  func snapshot() -> LiveInputTranscriptionResult {
    LiveInputTranscriptionResult(text: text, languageCode: languageCode)
  }
}

private struct LiveTranslationResult: Sendable {
  let audioByteCount: Int
  let outputTranscript: String
  let outputLanguageCode: String?
}

private actor TranslationCollector {
  private var audioByteCount = 0
  private var outputTranscript = ""
  private var outputLanguageCode: String?

  func record(audioBytes: Int,
              outputTranscription: LiveAudioTranscription?) -> LiveTranslationResult {
    audioByteCount += audioBytes
    if let chunk = outputTranscription?.text {
      outputTranscript += chunk
    }
    if let detectedLanguage = outputTranscription?.languageCode, !detectedLanguage.isEmpty {
      outputLanguageCode = detectedLanguage
    }
    return snapshot()
  }

  func snapshot() -> LiveTranslationResult {
    LiveTranslationResult(
      audioByteCount: audioByteCount,
      outputTranscript: outputTranscript,
      outputLanguageCode: outputLanguageCode
    )
  }
}

extension LiveServerContent {
  /// Text of the output `LiveAudioTranscript`, or an empty string if it's missing.
  func outputAudioText() -> String {
    outputAudioTranscription?.text ?? ""
  }
}

/// Generate silent audio data that has a specific duration.
func generateRawPCMSilence(duration: TimeInterval) -> Data {
  // gemini uses 16khz mono
  let sampleRate = 16000
  // gemini uses 16-bit
  let bytesPerSample = 2

  let totalSamples = Int(duration * Double(sampleRate))
  let totalBytes = totalSamples * bytesPerSample
  return Data(repeating: 0, count: totalBytes)
}
