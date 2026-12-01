import AuthenticationServices

@available(iOS 15.0, *)
struct RNPasskeyHandler {
  var resolve: RCTPromiseResolveBlock
  var reject: RCTPromiseRejectBlock
  
  init(_ resolve: @escaping RCTPromiseResolveBlock, _ reject: @escaping RCTPromiseRejectBlock) {
    self.resolve = resolve
    self.reject = reject
  }
}

@objc(Passkey)
@available(iOS 15.0, *)
public class Passkey: NSObject, RNPasskeyResultHandler {
  var passkeyDelegate: PasskeyDelegate?;
  var passkeyHandler: RNPasskeyHandler?;
  private var authController: ASAuthorizationController?;
  // Tracks whether the in-flight request used immediate (silent) mediation, so a
  // `.canceled` (1001) result can be disambiguated as "no credential available".
  private var preferImmediatelyAvailable: Bool = false;

  /**
   Main create entrypoint
   */
  @objc(create:withForcePlatformKey:withForceSecurityKey:withResolver:withRejecter:)
  func create(_ request: String, forcePlatformKey: Bool, forceSecurityKey: Bool, resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) -> Void {
    do {
      passkeyHandler = RNPasskeyHandler(resolve, reject);
      // Create never uses immediate mediation; reset so a stale flag from a prior
      // getImmediate() cannot mislabel a create cancellation as NoCredentials.
      self.preferImmediatelyAvailable = false;

      // Decode request object
      let requestData = request.data(using: .utf8)!;
      let requestJSON = try JSONDecoder().decode(RNPasskeyCredentialCreationOptions.self, from: requestData);
      
      // Convert challenge to Data
      guard let challenge: Data = Data(base64URLEncoded: requestJSON.challenge) else {
        handleError(RNPasskeyError(type: .invalidChallenge));
        return;
      }
      
      // Convert userId to Data
      guard let userId: Data = Data(base64URLEncoded: requestJSON.user.id) else {
         handleError(RNPasskeyError(type: .invalidUser));
         return;
       }
      
      // Create requests
      let platformKeyRequest: ASAuthorizationRequest = try self.configureCreatePlatformRequest(challenge: challenge, userId: userId, request: requestJSON);
      let securityKeyRequest: ASAuthorizationRequest = self.configureCreateSecurityKeyRequest(challenge: challenge, userId: userId, request: requestJSON);
        
      // Get authorization controller
      let authController: ASAuthorizationController = self.configureAuthController(forcePlatformKey: forcePlatformKey, forceSecurityKey: forceSecurityKey, platformKeyRequest: platformKeyRequest, securityKeyRequest: securityKeyRequest);

      let passkeyDelegate = PasskeyDelegate(completionHandler: self);
      
      // Keep a reference to the delegate object
      self.passkeyDelegate = passkeyDelegate;
      self.authController = authController;
      self.scheduleTimeout(requestJSON.timeout, for: authController);
      
      // Perform the authorization
      passkeyDelegate.performAuthForController(controller: authController);

    } catch let error as NSError {
      handleError(handleErrorCode(error: error));
    }
  }

  /**
   Main get entrypoint
   */
  @objc(get:withForcePlatformKey:withForceSecurityKey:withPreferImmediatelyAvailable:withResolver:withRejecter:)
  func get(_ request: String, forcePlatformKey: Bool, forceSecurityKey: Bool, preferImmediatelyAvailable: Bool, resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) -> Void {
    do {
      passkeyHandler = RNPasskeyHandler(resolve, reject);
      self.preferImmediatelyAvailable = preferImmediatelyAvailable;

      // Decode request object
      let requestData = request.data(using: .utf8)!;
      let requestJSON = try JSONDecoder().decode(RNPasskeyCredentialRequestOptions.self, from: requestData);
      
      // Convert challenge to Data
      guard let challenge: Data = Data(base64URLEncoded: requestJSON.challenge) else {
        handleError(RNPasskeyError(type: .invalidChallenge));
        return;
      }
      
      let platformKeyRequest: ASAuthorizationRequest = try self.configureGetPlatformRequest(challenge: challenge, request: requestJSON);
      let securityKeyRequest: ASAuthorizationRequest = self.configureGetSecurityKeyRequest(challenge: challenge, request: requestJSON);
      
      // Get authorization controller
      let authController: ASAuthorizationController = self.configureAuthController(forcePlatformKey: forcePlatformKey, forceSecurityKey: forceSecurityKey, platformKeyRequest: platformKeyRequest, securityKeyRequest: securityKeyRequest);
      
      let passkeyDelegate = PasskeyDelegate(completionHandler: self);
      
      // Keep a reference to the delegate object
      self.passkeyDelegate = passkeyDelegate;
      self.authController = authController;
      self.scheduleTimeout(requestJSON.timeout, for: authController);

      // Perform the authorization
      passkeyDelegate.performAuthForController(controller: authController, preferImmediatelyAvailable: preferImmediatelyAvailable);

    } catch let error as NSError {
      handleError(handleErrorCode(error: error));
    }
  }

  /**
   Cancels the request in flight, if any: its promise rejects with `Aborted` and the system
   sheet is dismissed (see `endRequest`).
   */
  @objc(cancel)
  func cancel() -> Void {
    DispatchQueue.main.async {
      self.endRequest(RNPasskeyError(type: .aborted, message: "The request was cancelled by the app."));
    }
  }

  /**
   Honours the WebAuthn `timeout` (in ms) of a request: AuthenticationServices has no timeout
   of its own, so without this the sheet stays up for as long as the user leaves it. Once the
   time is up the request rejects with `TimedOut` and its sheet is dismissed, like `cancel()`.
   A no-op once that request has settled or another one has started.
   */
  private func scheduleTimeout(_ timeout: Int?, for controller: ASAuthorizationController) {
    guard let timeout = timeout, timeout > 0 else {
      return;
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(timeout)) { [weak self, weak controller] in
      guard let self = self, let controller = controller, self.authController === controller else {
        return;
      }
      self.endRequest(RNPasskeyError(type: .timedOut, message: "The request timed out."));
    }
  }

  /**
   Ends the request in flight before the system does: its promise rejects with `error` right
   away, and on iOS 16+ `ASAuthorizationController.cancel()` dismisses the sheet. iOS 15 has no
   way to close it, so there the sheet stays up until the user dismisses it.

   The delegate is detached first, so the `.canceled` (1001) the controller reports afterwards
   cannot reject a request started in the meantime. Main queue only: the delegate callbacks
   settle the promise there too, so a request cannot settle twice.
   */
  private func endRequest(_ error: RNPasskeyError) {
    let controller = authController;
    authController = nil;
    controller?.delegate = nil;
    passkeyDelegate = nil;

    if let handler = passkeyHandler {
      passkeyHandler = nil;
      handler.reject(error.type.rawValue, error.message, nil);
    }

    if #available(iOS 16.0, *) {
      controller?.cancel();
    }
  }
  
  /**
   WebAuthn Signal API: report a credential the relying party no longer recognizes so the
   system removes/hides it. `credentialId` is base64url. No-ops below iOS 26 (ASCredentialUpdater
   is unavailable). Best-effort: resolves once the request is accepted.

   Use when unauthenticated / after a failed sign-in (single credential, no user handle). For the
   authenticated full-set reconcile, use `signalAllAcceptedCredentials` instead.
   */
  @objc(signalUnknownCredential:withCredentialId:withResolver:withRejecter:)
  func signalUnknownCredential(_ rpId: String, credentialId: String, resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) -> Void {
    guard #available(iOS 26.0, *) else {
      resolve(nil);
      return;
    }
    guard let credentialIDData: Data = Data(base64URLEncoded: credentialId) else {
      reject("InvalidCredentialId", "credentialId is not valid base64url", nil);
      return;
    }
    Task {
      do {
        try await ASCredentialUpdater().reportUnknownPublicKeyCredential(
          relyingPartyIdentifier: rpId,
          credentialID: credentialIDData
        );
        resolve(nil);
      } catch {
        reject("SignalFailed", error.localizedDescription, error);
      }
    }
  }

  /**
   WebAuthn Signal API: report the complete set of credential ids the relying party still accepts
   for (rpId, userId); the system removes any stored credentials not in the list. `userId` is
   base64url and `allAcceptedCredentialIdsJson` is a JSON-encoded array of base64url ids. No-ops
   below iOS 26.

   Use when authenticated (needs the user handle + full accepted set); authoritatively prunes.
   For a single credential when unauthenticated, use `signalUnknownCredential` instead.
   */
  @objc(signalAllAcceptedCredentials:withUserId:withAllAcceptedCredentialIdsJson:withResolver:withRejecter:)
  func signalAllAcceptedCredentials(_ rpId: String, userId: String, allAcceptedCredentialIdsJson: String, resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) -> Void {
    guard #available(iOS 26.0, *) else {
      resolve(nil);
      return;
    }
    guard let userHandle: Data = Data(base64URLEncoded: userId) else {
      reject("InvalidUserId", "userId is not valid base64url", nil);
      return;
    }
    guard let idStrings = try? JSONDecoder().decode([String].self, from: Data(allAcceptedCredentialIdsJson.utf8)) else {
      reject("InvalidCredentialIds", "allAcceptedCredentialIds is not a valid JSON array", nil);
      return;
    }
    var acceptedCredentialIDs: [Data] = [];
    for id in idStrings {
      guard let data: Data = Data(base64URLEncoded: id) else {
        reject("InvalidCredentialId", "an accepted credential id is not valid base64url", nil);
        return;
      }
      acceptedCredentialIDs.append(data);
    }
    Task {
      do {
        try await ASCredentialUpdater().reportAllAcceptedPublicKeyCredentials(
          relyingPartyIdentifier: rpId,
          userHandle: userHandle,
          acceptedCredentialIDs: acceptedCredentialIDs
        );
        resolve(nil);
      } catch {
        reject("SignalFailed", error.localizedDescription, error);
      }
    }
  }

  @objc(createRestoreCredential:withIsCloudBackupEnabled:withResolver:withRejecter:)
  func createRestoreCredential(_ request: String, isCloudBackupEnabled: Bool, resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) -> Void {
    reject(RNPasskeyErrorType.notSupported.rawValue, "Restore Credentials are only supported on Android.", nil);
  }

  @objc(getRestoreCredential:withResolver:withRejecter:)
  func getRestoreCredential(_ request: String, resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) -> Void {
    reject(RNPasskeyErrorType.notSupported.rawValue, "Restore Credentials are only supported on Android.", nil);
  }

  @objc(clearRestoreCredential:withRejecter:)
  func clearRestoreCredential(_ resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) -> Void {
    reject(RNPasskeyErrorType.notSupported.rawValue, "Restore Credentials are only supported on Android.", nil);
  }

  func onSuccess(_ data: PublicKeyCredentialJSON) {
    guard let handler = passkeyHandler else {
      print("passkeyHandler was nil");
      return
    }
    // Settled: a later `cancel()` or timeout must not reject this promise as well.
    passkeyHandler = nil;
    authController = nil;
    
    do {
      switch data {
      case .create(let createResponse):
        let data = try JSONEncoder().encode(createResponse);
        handler.resolve(try JSONSerialization.jsonObject(with: data));
        return
      case .get(let getResponse):
        let data = try JSONEncoder().encode(getResponse);
        handler.resolve(try JSONSerialization.jsonObject(with: data));
      }
    } catch let error as NSError {
      handler.reject(error.debugDescription, error.debugDescription, nil);
    }
  }
  
  func onError(_ error: any Error) {
    handleError(handleErrorCode(error: error));
  }
  
  /**
   Creates and returns security key create request
   */
  private func configureCreateSecurityKeyRequest(challenge: Data, userId: Data, request: RNPasskeyCredentialCreationOptions) -> ASAuthorizationSecurityKeyPublicKeyCredentialRegistrationRequest {
    
    let securityKeyProvider = ASAuthorizationSecurityKeyPublicKeyCredentialProvider(relyingPartyIdentifier: request.rp.id!);

    let authRequest = securityKeyProvider.createCredentialRegistrationRequest(challenge: challenge, 
                                                                              displayName: request.user.displayName,
                                                                              name: request.user.name,
                                                                              userID: userId);
    
    authRequest.credentialParameters = request.pubKeyCredParams.map({ $0.appleise() })
    if #available(iOS 17.4, *) {
      if let excludeCredentials = request.excludeCredentials {
        authRequest.excludedCredentials = excludeCredentials.map({ $0.getCrossPlatformDescriptor() })
      }
    }
    
    if let residentCredPref = request.authenticatorSelection?.residentKey {
      authRequest.residentKeyPreference = residentCredPref.appleise()
    }
    
    if let userVerificationPref = request.authenticatorSelection?.userVerification {
      authRequest.userVerificationPreference = userVerificationPref.appleise()
    }
    
    if let rpAttestationPref = request.attestation {
      authRequest.attestationPreference = rpAttestationPref.appleise()
    }
    
    return authRequest;
  }
  
  /**
   Creates and returns platform key create request
   */
  private func configureCreatePlatformRequest(challenge: Data, userId: Data, request: RNPasskeyCredentialCreationOptions) throws -> ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest {

    let platformProvider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: request.rp.id!);
    
    let authRequest = platformProvider.createCredentialRegistrationRequest(challenge: challenge, 
                                                                           name: request.user.name,
                                                                           userID: userId);
    
    // LargeBlob Extension
    if #available(iOS 17.0, *) {
      if let largeBlob = request.extensions?.largeBlob {
        authRequest.largeBlob = largeBlob.support?.appleise()
      }
    }
    
    // PRF Extension
    if #available(iOS 18.0, *) {
      if let prf = request.extensions?.prf {
        // If evalByCredential is present at registration we throw an "Unsupported" error as specified in the WebAuthn standard
        if prf.evalByCredential != nil {
          throw NSError(domain: "PRF Unsupported", code: 1)
        }
        
        if let first = prf.eval?.first {
          // If at least the first input value is present we will set it accordingly
          authRequest.prf = .inputValues(ASAuthorizationPublicKeyCredentialPRFRegistrationInput.InputValues(saltInput1: first, saltInput2: prf.eval?.second))
        } else {
          // Otherwise we only enable "shouldCheckForSupport"
          authRequest.prf = .checkForSupport
        }
      }
    }
    
    if #available(iOS 17.4, *) {
      if let excludeCredentials = request.excludeCredentials {
        authRequest.excludedCredentials = excludeCredentials.map({ $0.getPlatformDescriptor() })
      }
    }
    
    if let userVerificationPref = request.authenticatorSelection?.userVerification {
      authRequest.userVerificationPreference = userVerificationPref.appleise()
    }

    return authRequest;
  }
  
  /**
   Creates and returns platform key get request
   */
  private func configureGetPlatformRequest(challenge: Data, request: RNPasskeyCredentialRequestOptions) throws -> ASAuthorizationPlatformPublicKeyCredentialAssertionRequest {
    
    let platformProvider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: request.rpId);
    let authRequest = platformProvider.createCredentialAssertionRequest(challenge: challenge);
    
    // LargeBlob Extension
    if #available(iOS 17.0, *) {
      if request.extensions?.largeBlob?.read == true {
        authRequest.largeBlob = ASAuthorizationPublicKeyCredentialLargeBlobAssertionInput.read;
      }
      
      if let largeBlobWriteData = request.extensions?.largeBlob?.write {
        authRequest.largeBlob = ASAuthorizationPublicKeyCredentialLargeBlobAssertionInput.write(largeBlobWriteData)
      }
    }
    
    // PRF Extension
    if #available(iOS 18.0, *) {
      if let prf = request.extensions?.prf {
        // Check if evalByCredential is set first
        if prf.evalByCredential != nil {
          // If evalByCredential is present and allowCredentials is empty we throw an "Unsupported" error as specified in the WebAuthn standard

          if let allowCredentials = request.allowCredentials, allowCredentials.isEmpty {
            throw NSError(domain: "PRF Issue", code: 1)
          }
          
          if let inputValues = prf.toPerCredentialInputValues() {
            authRequest.prf = .perCredentialInputValues(inputValues)
          }
        } else if let first = prf.eval?.first {
          // If at least the first input value is present we will set it accordingly
          authRequest.prf = .inputValues(ASAuthorizationPublicKeyCredentialPRFRegistrationInput.InputValues(saltInput1: first, saltInput2: prf.eval?.second))
        }
      }
    }
    
    if let allowCredentials = request.allowCredentials {
      authRequest.allowedCredentials = allowCredentials.map({ $0.getPlatformDescriptor() })
    }
    
    if let userVerificationPref = request.userVerification {
      authRequest.userVerificationPreference = userVerificationPref.appleise()
    }
    
    return authRequest;
  }
  
  /**
   Creates and returns security key get request
   */
  private func configureGetSecurityKeyRequest(challenge: Data, request: RNPasskeyCredentialRequestOptions) -> ASAuthorizationSecurityKeyPublicKeyCredentialAssertionRequest {
    
    let securityKeyProvider = ASAuthorizationSecurityKeyPublicKeyCredentialProvider(relyingPartyIdentifier: request.rpId);
    
    let authRequest = securityKeyProvider.createCredentialAssertionRequest(challenge: challenge);
    
    if let allowCredentials = request.allowCredentials {
      authRequest.allowedCredentials = allowCredentials.map({ $0.getCrossPlatformDescriptor() })
    }
    
    if let userVerificationPref = request.userVerification {
      authRequest.userVerificationPreference = userVerificationPref.appleise()
    }
    
    return authRequest;
  }
  
  /**
   Creates and returns authorization controller depending on selected request types
   */
  private func configureAuthController(forcePlatformKey: Bool, forceSecurityKey: Bool, platformKeyRequest: ASAuthorizationRequest, securityKeyRequest: ASAuthorizationRequest) -> ASAuthorizationController {
    if (forcePlatformKey) {
      return ASAuthorizationController(authorizationRequests: [platformKeyRequest]);
    }
    
    if (forceSecurityKey) {
      return ASAuthorizationController(authorizationRequests: [securityKeyRequest]);
    }

    return ASAuthorizationController(authorizationRequests: [platformKeyRequest, securityKeyRequest]);
  }
  
  /**
   Handles ASAuthorization error codes
  */
  private func handleErrorCode(error: Error) -> RNPasskeyError {
    let nsError = error as NSError;
    let errorCode = nsError.code;
    switch errorCode {
      case 1001:
      // Immediate (silent) mediation reports "no credential available" as
      // ASAuthorizationError.canceled (1001), indistinguishable *by code* from a
      // genuine user cancel. iOS separates them in whether the error carries a
      // failure reason:
      //
      //   no credential   NSLocalizedFailureReasonErrorKey = "No credentials available for login."
      //                   -> localizedDescription = "The operation couldn't be completed. <reason>"
      //   genuine cancel  no failure reason, and userInfo is empty
      //                   -> localizedDescription = "The operation couldn't be completed. (domain
      //                      error code.)", Foundation's generic fallback
      //
      // It is the *presence* of the reason that is the signal, never its text, so this stays
      // locale-independent. Verified against both outcomes on iOS 26.5 (simulator) and 26.6 (device).
      //
      // This keeps iOS consistent with Android, where Credential Manager already
      // separates GetCredentialCancellationException from NoCredentialException.
      if preferImmediatelyAvailable, nsError.localizedFailureReason != nil {
        return RNPasskeyError(type: .noCredentials, message: error.localizedDescription);
      }
      // Fallback for OS versions that do not populate the failure reason. The system only asks for a
      // presentation anchor when it is about to show the credential sheet, and under immediate
      // mediation it only shows the sheet when a credential exists — so no anchor request means the
      // probe found nothing and failed silently, which is what getImmediate() promises.
      //
      // Not the primary signal: on iOS 26 the anchor is requested either way, even when nothing is
      // presented, so this check cannot discriminate there.
      if preferImmediatelyAvailable, #available(iOS 16.0, *) {
        if passkeyDelegate?.didRequestPresentationAnchor != true {
          return RNPasskeyError(type: .noCredentials, message: error.localizedDescription);
        }
      }
      return RNPasskeyError(type: .cancelled, message: error.localizedDescription);
      case 1004:
      return RNPasskeyError(type: .requestFailed, message: error.localizedDescription);
      case 1005:
      return RNPasskeyError(type: .noCredentials, message: error.localizedDescription);
      case 1006:
      return RNPasskeyError(type: .credentialAlreadyExists, message: error.localizedDescription);
      case 4004:
      return RNPasskeyError(type: .badConfiguration, message: error.localizedDescription);
      case 31:
      return RNPasskeyError(type: .timedOut, message: error.localizedDescription);
      case 1:
      return RNPasskeyError(type: .notSupported, message: error.localizedDescription);
      default:
      return RNPasskeyError(type: .unknown, message: error.localizedDescription);
    }
  }
  
  private func handleError(_ error: RNPasskeyError) {
    guard let handler = passkeyHandler else {
      print("passkeyHandler was nil");
      return
    }
    // Settled: a later `cancel()` or timeout must not reject this promise as well.
    passkeyHandler = nil;
    authController = nil;
    
    handler.reject(error.type.rawValue, error.message, nil);
  }
}

