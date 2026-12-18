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

public enum FirebaseAppNames {
  /// The name, or a substring of the name, of Firebase apps where App Check is not configured.
  public static let appCheckNotConfigured = "app-check-not-configured"

  /// The name of a Firebase app with no billing account (i.e., the "Spark" plan).
  public static let spark = "spark"
}

public enum ModelNames {
  public static let gemini2_5_FlashImage = "gemini-2.5-flash-image"
  public static let gemini2_5_Flash = "gemini-2.5-flash"
  public static let gemini2_5_FlashLite = "gemini-2.5-flash-lite"
  public static let gemini2_5_FlashLive = "gemini-live-2.5-flash-native-audio"
  public static let gemini2_5_FlashLivePreview = "gemini-2.5-flash-native-audio-preview-12-2025"
  public static let gemini2_5_Pro = "gemini-2.5-pro"
  public static let gemini3_1_FlashLite = "gemini-3.1-flash-lite"
  public static let gemini3_1_FlashImage = "gemini-3.1-flash-image"
  public static let gemini3_5_LiveTranslatePreview = "gemini-3.5-live-translate-preview"
  public static let gemini3_5_TranscribeLive = "gemini-3.5-transcribe-live"
  public static let gemini3_5_TranscribePreview = "gemini-3.5-transcribe-preview"
  public static let gemini3_8_FlashTTS = "gemini-3.8-flash-tts"
  public static let gemini3_8_FlashLiteTTS = "gemini-3.8-flash-lite-tts"
  public static let gemini3_8_Live = "gemini-3.8-live"
  public static let gemini3_8_LiveExtendedThinking = "gemini-3.8-live-extended-thinking"
  public static let gemma4_31B = "gemma-4-31b-it"
}
