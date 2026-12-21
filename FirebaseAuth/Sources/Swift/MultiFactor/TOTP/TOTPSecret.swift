// Copyright 2023 Google LLC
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

import Foundation
#if COCOAPODS
  internal import GoogleUtilities
#else
  internal import GoogleUtilities_Environment
#endif

#if os(iOS) || os(macOS)
  #if os(iOS)
    import UIKit
  #elseif os(macOS)
    import AppKit
  #endif

  /// The subclass of base class MultiFactorAssertion, used to assert ownership of a TOTP
  /// (Time-based One Time Password) second factor.
  ///
  /// This class is available on iOS and macOS.
  @objc(FIRTOTPSecret) open class TOTPSecret: NSObject {
    /// Returns the shared secret key/seed used to generate time-based one-time passwords.
    @objc open func sharedSecretKey() -> String {
      return secretKey
    }

    /// Returns a QRCode URL as described in
    /// https://github.com/google/google-authenticator/wiki/Key-Uri-Format.
    ///
    /// This can be displayed to the user as a QRCode to be scanned into a TOTP app like Google
    /// Authenticator.
    /// - Parameter accountName: The name of the account/app.
    /// - Parameter issuer: Issuer of the TOTP(likely the app name).
    /// - Returns: A QRCode URL string.
    @objc(generateQRCodeURLWithAccountName:issuer:)
    open func generateQRCodeURL(withAccountName accountName: String,
                                issuer: String) -> String {
      guard let hashingAlgorithm, codeLength > 0 else {
        return ""
      }
      return "otpauth://totp/\(issuer):\(accountName)?secret=\(secretKey)&issuer=\(issuer)" +
        "&algorithm=\(hashingAlgorithm)&digits=\(codeLength)"
    }

    /// Opens the specified QR Code URL in a password manager like iCloud Keychain.
    ///
    /// See more details
    /// [here](https://developer.apple.com/documentation/authenticationservices/securing_logins_with_icloud_keychain_verification_codes)
    @MainActor @objc(openInOTPAppWithQRCodeURL:)
    open func openInOTPApp(withQRCodeURL qrCodeURL: String) {
      if GULAppEnvironmentUtil.isAppExtension() {
        // App extensions should not call [UIApplication sharedApplication] or [NSWorkspace
        // sharedWorkspace], even if they respond to it.
        return
      }

      #if os(iOS)
        // Using reflection here to avoid build errors in extensions.
        let sel = NSSelectorFromString("sharedApplication")
        guard UIApplication.responds(to: sel),
              let rawApplication = UIApplication.perform(sel),
              let application = rawApplication.takeUnretainedValue() as? UIApplication else {
          return
        }
        guard let url = URL(string: qrCodeURL) else {
          AuthLog.logError(code: "I-AUT000019",
                           message: "Cannot open TOTP QR code URL: malformed URL.")
          return
        }
        if application.canOpenURL(url) {
          application.open(url, options: [:], completionHandler: nil)
        } else {
          AuthLog.logError(
            code: "I-AUT000019",
            message: "Cannot open TOTP QR code URL: no compatible OTP app available or " +
              "'otpauth' missing from LSApplicationQueriesSchemes."
          )
        }
      #elseif os(macOS)
        if let url = URL(string: qrCodeURL) {
          NSWorkspace.shared.open(url)
        } else {
          AuthLog.logError(code: "I-AUT000019",
                           message: "Cannot open TOTP QR code URL: malformed URL.")
        }
      #endif
    }

    /// Shared secret key/seed used for enrolling in TOTP MFA and generating OTPs.
    private let secretKey: String

    /// The hashing algorithm used to generate the one-time passwords, for example `"SHA1"`, or
    /// `nil` if the server didn't return one.
    @objc public let hashingAlgorithm: String?

    /// The number of digits in each one-time password, or `0` if the server didn't return it.
    @objc public let codeLength: Int

    /// The interval, in seconds, after which the one-time password changes, or `0` if the server
    /// didn't return it.
    @objc public let codeIntervalSeconds: Int

    /// The time by which enrollment must be completed with a one-time password, or `nil` if the
    /// server didn't return one or it couldn't be parsed.
    ///
    /// This can be used to show a countdown of when to enter the one-time password.
    @objc public let enrollmentCompletionDeadline: Date?

    /// Additional session information.
    let sessionInfo: String?

    init(secretKey: String, hashingAlgorithm: String?, codeLength: Int, codeIntervalSeconds: Int,
         enrollmentCompletionDeadline: Date?, sessionInfo: String?) {
      self.secretKey = secretKey
      self.hashingAlgorithm = hashingAlgorithm
      self.codeLength = codeLength
      self.codeIntervalSeconds = codeIntervalSeconds
      self.enrollmentCompletionDeadline = enrollmentCompletionDeadline
      self.sessionInfo = sessionInfo
    }
  }

#endif
