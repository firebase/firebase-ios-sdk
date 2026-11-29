// Copyright 2021 Google LLC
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

  @usableFromInline
  typealias _ObjC_HeartbeatsPayload = _FirebaseCoreObjCImpl._ObjC_HeartbeatsPayload

  extension _FirebaseCoreObjCImpl {
    /// A model object representing a payload of heartbeat data intended for sending in network
    /// requests.
    @usableFromInline
    @objc(FIRHeartbeatsPayload)
    final class _ObjC_HeartbeatsPayload: NSObject, HTTPHeaderRepresentable, Sendable {
      /// The underlying Swift structure.
      private let heartbeatsPayload: HeartbeatsPayload

      /// Designated initializer.
      /// - Parameter heartbeatsPayload: A native-Swift heartbeats payload.
      init(_ heartbeatsPayload: HeartbeatsPayload) {
        self.heartbeatsPayload = heartbeatsPayload
      }

      /// Returns a processed payload string intended for use in a HTTP header.
      /// - Returns: A string value from the heartbeats payload.
      @objc func headerValue() -> String {
        heartbeatsPayload.headerValue()
      }

      /// A Boolean value indicating whether the payload is empty.
      @objc var isEmpty: Bool {
        heartbeatsPayload.isEmpty
      }
    }
  }
#endif // _runtime(_ObjC)
