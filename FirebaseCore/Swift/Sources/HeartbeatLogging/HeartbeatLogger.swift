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

#if _runtime(_ObjC)
  import Foundation

  /// Internal mirror of `FIRHeartbeatLoggerProtocol` (declared in
  /// `FirebaseCore/Extension/FIRHeartbeatLogger.h`). The ObjC runtime unifies both declarations
  /// into a single `Protocol *` object by name. Kept `private` so `swiftc -application-extension`
  /// does not emit a duplicate `@protocol` into `FirebaseCore-Swift.h`.
  @objc(FIRHeartbeatLoggerProtocol)
  private protocol HeartbeatLoggerProtocol: NSObjectProtocol, Sendable {
    @objc func log()
    @objc func heartbeatCodeForToday() -> Int
    @objc(asyncHeaderValueWithCompletionHandler:)
    func asyncHeaderValue(completionHandler: @escaping @Sendable (String?) -> Void)
    @objc func headerValue() -> String?
  }

  /// Returns a nullable string header value from a given heartbeats payload.
  @usableFromInline
  @_cdecl("FIRHeaderValueFromHeartbeatsPayload")
  func _firHeaderValueFromHeartbeatsPayload(_ heartbeatsPayload: _ObjC_HeartbeatsPayload?)
    -> NSString? {
    guard let heartbeatsPayload, !heartbeatsPayload.isEmpty else {
      return nil
    }
    return heartbeatsPayload.headerValue() as NSString
  }

  typealias HeartbeatLogger = _FirebaseCoreObjCImpl.HeartbeatLogger

  extension _FirebaseCoreObjCImpl {
    /// A thread-safe, synchronized object that logs and flushes platform logging info.
    ///
    /// Kept non-final with `@objc dynamic` members while Objective-C unit tests still mock it with
    /// OCMock.
    @usableFromInline
    @objc(FIRHeartbeatLogger)
    class HeartbeatLogger: NSObject, HeartbeatLoggerProtocol, @unchecked Sendable {
      private let heartbeatController: HeartbeatController
      private let userAgentProvider: @Sendable () -> String

      @objc(initWithAppID:)
      dynamic convenience init(appID: String) {
        self.init(appID: appID, userAgentProvider: Self.currentUserAgent)
      }

      @objc(initWithAppID:userAgentProvider:)
      dynamic init(appID: String, userAgentProvider: @escaping @Sendable () -> String) {
        heartbeatController = HeartbeatController(id: appID)
        self.userAgentProvider = userAgentProvider
        super.init()
      }

      private static func currentUserAgent() -> String {
        let selector = NSSelectorFromString("firebaseUserAgent")
        guard FirebaseApp.responds(to: selector),
              let unmanaged = FirebaseApp.perform(selector),
              let userAgent = unmanaged.takeUnretainedValue() as? String else {
          return ""
        }
        return userAgent
      }

      @objc
      dynamic func log() {
        let userAgent = userAgentProvider()
        heartbeatController.log(userAgent)
      }

      @objc
      dynamic func headerValue() -> String? {
        let payload = flushHeartbeatsIntoPayload()
        return payload.isEmpty ? nil : payload.headerValue()
      }

      @objc(asyncHeaderValueWithCompletionHandler:)
      dynamic func asyncHeaderValue(completionHandler: @escaping @Sendable (String?) -> Void) {
        flushHeartbeatsIntoPayload { payload in
          completionHandler(payload.isEmpty ? nil : payload.headerValue())
        }
      }

      @objc
      dynamic func flushHeartbeatsIntoPayload() -> _ObjC_HeartbeatsPayload {
        _ObjC_HeartbeatsPayload(heartbeatController.flush())
      }

      @objc(flushHeartbeatsIntoPayloadWithCompletionHandler:)
      dynamic func flushHeartbeatsIntoPayload(completionHandler: @escaping @Sendable (_ObjC_HeartbeatsPayload)
        -> Void) {
        heartbeatController.flushAsync { heartbeatsPayload in
          completionHandler(_ObjC_HeartbeatsPayload(heartbeatsPayload))
        }
      }

      @objc
      dynamic func heartbeatCodeForToday() -> Int {
        let todaysHeartbeatPayload = heartbeatController.flushHeartbeatFromToday()
        // Matches FIRDailyHeartbeatCodeNone (0) and FIRDailyHeartbeatCodeSome (2).
        return todaysHeartbeatPayload.isEmpty ? 0 : 2
      }
    }
  }
#endif // _runtime(_ObjC)
