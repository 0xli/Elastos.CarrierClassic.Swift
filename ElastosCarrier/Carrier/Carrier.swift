/*
 * Copyright (c) 2018 Elastos Foundation
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

import Foundation

@inline(__always) internal func getErrorCode() -> Int {
    let error = carrier_get_error()
    return Int(error & 0x7FFFFFFF)
}

/// The class representing carrier node.
@objc(ELACarrier)
public class Carrier: NSObject {
    
    public typealias CarrierFriendInviteResponseHandler =
        (_ carrier: Carrier, _ from: String, _ status: Int, _ reason: String?,
        _ data: String?) -> Void

    public typealias CarrierFriendMessageReceiptResponseHandler =
        (_ msgid: UInt32, _ status: CarrierReceiptState) -> Void

    /// A receipt with the reason for an `.Error` state: `error` is what
    /// `carrier_get_error()` held inside the native callback (for example
    /// `CarrierError.isNotFriend`), nil for any other state.
    public typealias CarrierFriendMessageReceiptErrorHandler =
        (_ msgid: UInt32, _ status: CarrierReceiptState, _ error: CarrierError?) -> Void

    /// Carrier node App message max length.
    @objc public static let MAX_APP_MESSAGE_LEN: Int = 2048
    
    private static let TAG: String = "Carrier"
    private static let MAX_ADDRESS_LEN: Int = 52;
    private static let MAX_ID_LEN: Int = 45
    /// The core's own cap, CARRIER_MAX_APP_BULKMSG_LEN (16 MiB, carrier.h). It was
    /// 5 MiB here, which refused every larger message before the core saw it;
    /// the core still refuses more than 5 MiB to a legacy (proto 0) friend.
    private let ELA_MAX_APP_BULKMSG_LEN = (16 * 1024 * 1024)
    internal var ccarrier: OpaquePointer?
    private  var didKill : Bool
    private  let semaph  : DispatchSemaphore
    
    internal weak var delegate: CarrierDelegate?
    
    internal var friends: [CarrierFriendInfo]
    
    internal var groups: [String: CarrierGroup]
    
    /// Get current carrier node version.
    ///
    /// - Returns: The current carrier node version.
    @objc(getVersion)
    public static func getVersion() -> String {
        return String(cString: carrier_get_version())
    }
    
    /// Check if the carrier address ID is valid.
    ///
    /// - Parameter address: The carrier address to be check
    ///
    /// - Returns: True if carrier address is valid, otherwise false
    @objc(isValidAddress:)
    public static func isValidAddress(_ address: String) -> Bool {
        return (Base58.decode(address)?.count == 38)
    }
    
    /// Check if the carrier public ID is valid.
    ///
    /// - Parameter id: The carrier id to be check
    ///
    /// - Returns: True if carrier id is valid, otherwise false
    @objc(isValidUserId:)
    public static func isValidUserId(_ id: String) -> Bool {
        return (Base58.decode(id)?.count == 32)
    }
    
    /// Extract ID from the carrier node address.
    ///
    /// - Parameter address: The carrier node address.
    ///
    /// - Returns: Valid Id if carrier node address is valid, otherwise nil
    @objc(getUserIdFromAddress:)
    public static func getUserIdFromAddress(_ address: String) -> String? {
        if let addr = Base58.decode(address), addr.count == 38 {
            return Base58.encode(Array(addr.prefix(32)))
        } else {
            return nil
        }
    }
    
    /// Create node  instance. After initialize the instance,
    /// it's ready to start and therefore connect to the carrier network.
    ///
    /// - Parameters:
    ///   - options: The options to set for carrier node
    ///   - delegate: The delegate for carrier node to comply with
    ///
    /// - Throws: CarrierError
    @objc(createInstance:delegate:error:)
    public static func createInstance(options: CarrierOptions, delegate: CarrierDelegate) throws -> Carrier {
        var copts = convertCarrierOptionsToCOptions(options)
        defer {
            cleanupCOptions(copts)
        }

        let carrier = Carrier(delegate)
        var chandler = getNativeHandlers()
        let cctx = Unmanaged.passUnretained(carrier).toOpaque()

        let ccarrier = carrier_new(&copts, &chandler, cctx)
        guard let _ = ccarrier else {
            let errno = getErrorCode()
            Log.e(TAG, "Create native carrier instance error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        carrier.ccarrier = ccarrier

        let cb: CGroupsIterateCallback = { (cgroupId, ctxt) in
            if cgroupId != nil {
                let carrier = ctxt!.assumingMemoryBound(to: Carrier.self).pointee
                let groupId = String(cString: cgroupId!)
                let group = CarrierGroup(carrier.ccarrier, groupId, carrier.delegate!)

                carrier.groups[groupId] = group
            }
            return true
        }

        var _carrier = carrier
        let result = withUnsafeMutablePointer(to: &_carrier) { (ptr) -> Int32 in
            let cctxt = UnsafeMutableRawPointer(ptr)
            return carrier_get_groups(ccarrier, cb, cctxt)
        }

        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Get current user's friends error: 0x%X", errno)
            carrier_kill(ccarrier)
            throw CarrierError.FromErrorCode(errno: errno)
        }

        carrier.didKill = false

        Log.i(TAG, "Native carrier node instance created.")
        return carrier
    }
    
    private init(_ delegate: CarrierDelegate) {
        self.delegate = delegate
        self.didKill = true
        self.semaph = DispatchSemaphore(value: 0)
        self.friends = [CarrierFriendInfo]()
        self.groups = [String: CarrierGroup]()
        super.init()
    }
    
    deinit {
        kill()
    }
    
    /// Start carrier node asynchronously to connect to carrier network.
    /// If the connection to network is successful, carrier node starts
    /// working.
    ///
    /// - Parameter iterateInterval: Internal loop interval, in milliseconds
    ///
    /// - Throws: CarrierError
    @objc(start:error:)
    public func start(iterateInterval: Int = 0) throws {
        guard iterateInterval >= 0 else {
            throw CarrierError.InvalidArgument
        }
        
        let backgroundQueue = DispatchQueue(label: "org.elastos.queue",
                                            qos: .background, target: nil)
        weak var weakSelf = self
        
        backgroundQueue.async {
            Log.i(Carrier.TAG, "Native carrier node started.")
            _ = carrier_run(weakSelf?.ccarrier, Int32(iterateInterval))
            Log.i(Carrier.TAG, "Native carrier node stopped.")
            
            DispatchQueue.global(qos: .background).async {
                weakSelf?.semaph.signal()
            }
        }
    }
    
    /// Disconnect carrier node from the server, and destroy all associated
    /// resources to carrier node instance.
    ///
    /// After calling the method, the carrier node instance becomes invalid,
    /// and can not be refered any more.
    @objc(kill)
    public func kill() {
        objc_sync_enter(self)
        
        if (!didKill) {
            Log.d(Carrier.TAG, "Actively to kill native carrier node ...");
            
            carrier_kill(ccarrier)
            ccarrier = nil
            semaph.wait()
            delegate = nil
            didKill = true
            Log.i(Carrier.TAG, "Native carrier node killed and exited")
        }
        
        objc_sync_exit(self)
    }
    
    /// Get node address associated with carrier node instance.
    ///
    /// Returns: The node address
    @objc(getAddress)
    public func getAddress() -> String {
        let len = Carrier.MAX_ADDRESS_LEN + 1
        var data = Data(count: len);
        
        let address = data.withUnsafeMutableBytes() {
            (ptr: UnsafeMutablePointer<Int8>) -> String in
            return String(cString: carrier_get_address(ccarrier, ptr, len))
        }
        
        Log.d(Carrier.TAG, "Current carrier address: \(address)")
        return address;
    }
    
    /// Get node identifier associated with the carrier node instance.
    ///
    /// - Returns: The node identifier
    @objc(getNodeId)
    public func getNodeId() -> String {
        let len  = Carrier.MAX_ID_LEN + 1
        var data = Data(count: len)
        
        let nodeId = data.withUnsafeMutableBytes() {
            (ptr: UnsafeMutablePointer<Int8>) -> String in
            return String(cString: carrier_get_nodeid(ccarrier, ptr, len))
        }
        
        Log.d(Carrier.TAG, "Current carrier NodeId: \(nodeId)")
        return nodeId
    }
    
    /// Get user identifier associated with the carrier node instance.
    ///
    /// - Returns: The user identifier
    @objc(getUserId)
    public func getUserId() -> String {
        let len  = Carrier.MAX_ID_LEN + 1
        var data = Data(count: len)
        
        let userId = data.withUnsafeMutableBytes() {
            (ptr: UnsafeMutablePointer<Int8>) -> String in
            return String(cString: carrier_get_userid(ccarrier, ptr, len))
        }
        
        Log.d(Carrier.TAG, "Current carrier UserId: \(userId)")
        return userId
    }

    // MARK: - AgentNet proto v2: client metadata, profile extension, identity signatures

    /// Set what this client advertises to friends: platform, OS and app
    /// version, and the protocol version the *app* implements — 2 only if the
    /// app answers DNPACK1 text delivery ACKs (Beagle does), else 0 or 1.
    @objc(setClientInfo:error:)
    public func setClientInfo(_ info: CarrierClientInfo) throws {
        guard info.platform.utf8.count <= 15, info.osVersion.utf8.count <= 31,
              info.appVersion.utf8.count <= 63 else {
            throw CarrierError.InvalidArgument
        }
        guard let carrier = ccarrier else { throw CarrierError.IllegalState }
        var cinfo = convertCarrierClientInfoToCClientInfo(info)
        let result = carrier_set_client_info(carrier, &cinfo)
        guard result >= 0 else {
            let errno = getErrorCode()
            Log.e(Carrier.TAG, "Set client info error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
    }

    /// What this client advertises.
    @objc(getClientInfoAndReturnError:)
    public func getClientInfo() throws -> CarrierClientInfo {
        guard let carrier = ccarrier else { throw CarrierError.IllegalState }
        var cinfo = CClientInfo()
        let result = carrier_get_client_info(carrier, &cinfo)
        guard result >= 0 else { throw CarrierError.FromErrorCode(errno: getErrorCode()) }
        return convertCClientInfoToCarrierClientInfo(cinfo)
    }

    /// What a friend's client advertised. `protoVersion` 0 is a legacy peer:
    /// no more than 5 MB per message to it, and no profile extension from it.
    @objc(getFriendClientInfo:error:)
    public func getFriendClientInfo(_ friendId: String) throws -> CarrierClientInfo {
        guard let carrier = ccarrier else { throw CarrierError.IllegalState }
        var cinfo = CClientInfo()
        let result = friendId.withCString { carrier_get_friend_client_info(carrier, $0, &cinfo) }
        guard result >= 0 else {
            let errno = getErrorCode()
            Log.e(Carrier.TAG, "Get client info of friend \(friendId) error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        return convertCClientInfoToCarrierClientInfo(cinfo)
    }

    /// Publish this identity's profile extension (avatar URL, link, ENS name,
    /// extra). Throws `CarrierError.InvalidArgument` when a field is too long
    /// or the whole userinfo would exceed the 1007-byte status message.
    @objc(setSelfProfileExt:error:)
    public func setSelfProfileExt(_ ext: CarrierProfileExt) throws {
        guard ext.avatarUrl.utf8.count <= 255, ext.url.utf8.count <= 255,
              ext.ens.utf8.count <= 63, ext.extra.utf8.count <= 255 else {
            throw CarrierError.InvalidArgument
        }
        guard let carrier = ccarrier else { throw CarrierError.IllegalState }
        var cext = convertCarrierProfileExtToCProfileExt(ext)
        let result = carrier_set_self_profile_ext(carrier, &cext)
        guard result >= 0 else {
            let errno = getErrorCode()
            Log.e(Carrier.TAG, "Set profile extension error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
    }

    @objc(getSelfProfileExtAndReturnError:)
    public func getSelfProfileExt() throws -> CarrierProfileExt {
        guard let carrier = ccarrier else { throw CarrierError.IllegalState }
        var cext = CProfileExt()
        let result = carrier_get_self_profile_ext(carrier, &cext)
        guard result >= 0 else { throw CarrierError.FromErrorCode(errno: getErrorCode()) }
        return convertCProfileExtToCarrierProfileExt(cext)
    }

    /// A friend's published profile extension (empty fields when none).
    @objc(getFriendProfileExt:error:)
    public func getFriendProfileExt(_ friendId: String) throws -> CarrierProfileExt {
        guard let carrier = ccarrier else { throw CarrierError.IllegalState }
        var cext = CProfileExt()
        let result = friendId.withCString { carrier_get_friend_profile_ext(carrier, $0, &cext) }
        guard result >= 0 else {
            let errno = getErrorCode()
            Log.e(Carrier.TAG, "Get profile extension of friend \(friendId) error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        return convertCProfileExtToCarrierProfileExt(cext)
    }

    /// What the most recent friend request from `userId` carried of the
    /// requester's profile: `avatarUrl` is the custom avatar URL ("" when the
    /// request had none); the punk id arrives as `info.gender` of the
    /// friend-request callback. Returns nil when no request from that userid
    /// is remembered (never received, or evicted: the SDK keeps the last 32).
    /// Call it from the friend-request callback and store the URL with the
    /// app's own pending request.
    @objc(getFriendRequestProfileExt:)
    public func getFriendRequestProfileExt(_ userId: String) -> CarrierProfileExt? {
        guard let carrier = ccarrier else { return nil }
        var cext = CProfileExt()
        let result = userId.withCString { carrier_get_friend_request_profile_ext(carrier, $0, &cext) }
        guard result >= 0 else { return nil }
        return convertCProfileExtToCarrierProfileExt(cext)
    }

    /// Sign a message with this Carrier identity (XEdDSA over the identity's
    /// X25519 key). Anyone holding the userid verifies it with
    /// `Carrier.identityVerify`; the JavaScript peer and beagle-web verify the
    /// same bytes. Behind "Sign in with Beagle" (sign
    /// `"decent-auth\n<origin>\n<nonce>"`) and beagles.eth registration.
    /// Signatures are randomized. Returns 64 bytes.
    @objc(identitySign:error:)
    public func identitySign(_ message: Data) throws -> Data {
        guard !message.isEmpty else { throw CarrierError.InvalidArgument }
        guard let carrier = ccarrier else { throw CarrierError.IllegalState }
        var signature = [UInt8](repeating: 0, count: 64)
        let result = signature.withUnsafeMutableBufferPointer { sig -> Int32 in
            message.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int32 in
                carrier_identity_sign(carrier,
                                      raw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                      message.count, sig.baseAddress)
            }
        }
        guard result >= 0 else {
            let errno = getErrorCode()
            Log.e(Carrier.TAG, "Identity sign error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        return Data(signature)
    }

    /// Verify a signature from `identitySign` (or the JavaScript peer)
    /// against a userid. Needs no Carrier instance; false for any bad input.
    @objc(identityVerifyUserId:message:signature:)
    public static func identityVerify(userId: String, message: Data, signature: Data) -> Bool {
        guard !userId.isEmpty, !message.isEmpty, signature.count == 64 else { return false }
        let result = userId.withCString { cuser -> Int32 in
            message.withUnsafeBytes { (m: UnsafeRawBufferPointer) -> Int32 in
                signature.withUnsafeBytes { (s: UnsafeRawBufferPointer) -> Int32 in
                    carrier_identity_verify(cuser,
                                            m.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                            message.count,
                                            s.baseAddress!.assumingMemoryBound(to: UInt8.self))
                }
            }
        }
        return result == 1
    }

    /// This identity's 32-byte secret key, for backup or moving the identity
    /// to another client. Store it in the Keychain only; the matching import
    /// is `CarrierOptions.secretKey` on a fresh data directory.
    @objc(exportSecretKeyAndReturnError:)
    public func exportSecretKey() throws -> Data {
        guard let carrier = ccarrier else { throw CarrierError.IllegalState }
        var secret = [UInt8](repeating: 0, count: 32)
        let result = secret.withUnsafeMutableBufferPointer { carrier_export_secret_key(carrier, $0.baseAddress) }
        guard result >= 0 else { throw CarrierError.FromErrorCode(errno: getErrorCode()) }
        defer { for i in secret.indices { secret[i] = 0 } }
        return Data(secret)
    }

    /// Create an accountless rendezvous authentication proof using the
    /// identity already loaded by this Carrier instance.
    ///
    /// This method performs no Carrier network operation. The private key and
    /// intermediate shared keys remain inside the native core.
    ///
    /// - Parameters:
    ///   - serverPublicKey: 32-byte ephemeral X25519 RSP node public key.
    ///   - transcript: Exact RSP authentication transcript bytes (1...65536).
    /// - Returns: A 32-byte HMAC-SHA256 proof.
    /// - Throws: CarrierError.InvalidArgument or the native Carrier error.
    @objc(createIdentityAuthProofWithServerPublicKey:transcript:error:)
    public func createIdentityAuthProof(serverPublicKey: Data,
                                        transcript: Data) throws -> Data {
        guard serverPublicKey.count == 32,
              !transcript.isEmpty,
              transcript.count <= 65536 else {
            throw CarrierError.InvalidArgument
        }
        guard let carrier = ccarrier else {
            throw CarrierError.IllegalState
        }

        var proof = [UInt8](repeating: 0, count: 32)
        let result = proof.withUnsafeMutableBufferPointer { proofBuffer -> Int32 in
            return serverPublicKey.withUnsafeBytes {
                (serverPointer: UnsafePointer<UInt8>) -> Int32 in
                return transcript.withUnsafeBytes {
                    (transcriptPointer: UnsafePointer<UInt8>) -> Int32 in
                    return carrier_identity_create_auth_proof(
                        carrier,
                        serverPointer,
                        transcriptPointer,
                        transcript.count,
                        proofBuffer.baseAddress)
                }
            }
        }

        guard result >= 0 else {
            let errno = getErrorCode()
            Log.e(Carrier.TAG, "Create identity auth proof error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        return Data(proof)
    }

    /// Update the nospam for carrier node address
    ///
    /// Update the 4-byte nospam part of the Carrier address with host byte order
    /// expected. Nospam for Carrier address is used to eliminate spam friend
    /// request.
    ///
    /// - Parameter newNospam: The new nospam to address.
    ///
    /// - Throws: CarrierError
    @objc(setSelfNospam:error:)
    public func setSelfNospam(_ newNospam: UInt32) throws {
        let result = carrier_set_self_nospam(ccarrier, newNospam)
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Set self nospam error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        Log.i(Carrier.TAG, "Current nospam updated.")
    }
    
    /// Get the nospam for Carrier address.
    ///
    /// Get the 4-byte nospam part of the Carrier address with host byte order
    /// expected. Nospam for Carrier address is used to eliminate spam friend
    /// request.
    ///
    /// - Returns: The current nospam.
    ///
    /// - Throws: CarrierError
    public func getSelfNospam() throws -> UInt32 {
        var nospam: UInt32 = 0
        let result = carrier_get_self_nospam(ccarrier, &nospam)
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Get self nospam error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        Log.i(Carrier.TAG, "Current node spam: \(nospam)")
        return nospam
    }
    
    @objc(getSelfNospam:)
    public func getSelfNospam(error: NSErrorPointer) -> UInt32 {
        var nospam: UInt32 = 0
        do {
            nospam = try getSelfNospam()
        } catch let aError as NSError {
            error?.pointee = aError
        }
        return nospam
    }
    
    /// Update self user information.
    ///
    /// After self user information changed, carrier node will update this
    /// information to network, and thereupon network broadcasts the change to
    //  all friends.
    
    /// - Parameter newUserInfo: The new user information to set
    ///
    /// - Throws: CarrierError
    @objc(setSelfUserInfo:error:)
    public func setSelfUserInfo(_ newUserInfo: CarrierUserInfo) throws {
        var cinfo = convertCarrierUserInfoToCUserInfo(newUserInfo)
        let result = carrier_set_self_info(ccarrier, &cinfo)
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Update self user infos error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        Log.i(Carrier.TAG, "Current user information updated.")
    }
    
    /// Get self user information.
    ///
    /// - Returns: The current user information
    ///
    /// - Throws: CarrierError
    @objc(getSelfUserInfo:)
    public func getSelfUserInfo() throws -> CarrierUserInfo {
        var cinfo = CUserInfo()
        let result = carrier_get_self_info(ccarrier, &cinfo)
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Get current user infos error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        let info = convertCUserInfoToCarrierUserInfo(cinfo)
        Log.d(Carrier.TAG, "Current user infos: \(info)")
        return info
    }
    
    /// Set self presence status
    ///
    /// - Parameter newPresence: The new presence status to friends.
    ///
    /// - Throws: CarrierError
    @objc(setSelfPresence:error:)
    public func setSelfPresence(_ newPresence: CarrierPresenceStatus) throws {
        let presence = convertCarrierPresenceStatusToCPresenceStatus(newPresence)
        let result = carrier_set_self_presence(ccarrier, presence)
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Set self presence error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        Log.d(Carrier.TAG, "Self presence updated to be: \(newPresence)")
    }
    
    /// Get self presence status
    ///
    /// - Returns: The current presence status
    ///
    /// - Throws: CarrierError
    public func getSelfPresence() throws -> CarrierPresenceStatus {
        var cpresence = CPresenceStatus_None
        let result = carrier_get_self_presence(ccarrier, &cpresence)
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Get self presence error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        let presence = convertCPresenceStatusToCarrierPresenceStatus(cpresence.rawValue)
        Log.d(Carrier.TAG, "Current self presence: \(presence)")
        return presence
    }
    
    @objc(getSelfPresence:)
    public func getSelfPresence(error: NSErrorPointer) -> CarrierPresenceStatus {
        var presence : CarrierPresenceStatus = .None
        do {
            presence = try getSelfPresence()
        } catch let aError as NSError {
            error?.pointee = aError
        }
        return presence
    }
    
    /// Check if carrier node instance is being ready.
    ///
    /// - Returns: true if the carrier node instance is ready, or false if not
    @objc(isReady)
    public func isReady() -> Bool {
        return carrier_is_ready(ccarrier)
    }

    /// Tell the node that the device's network changed (Wi-Fi to mobile data
    /// or back, a new address, a network again after none). On its next loop
    /// it makes its UDP socket again and contacts the bootstrap nodes and TCP
    /// relays again, instead of waiting to find out it is cut off. Safe from
    /// any thread; does nothing on a killed instance.
    @objc(networkChanged)
    public func networkChanged() {
        objc_sync_enter(self)
        defer { objc_sync_exit(self) }
        guard !didKill, let ccarrier = ccarrier else { return }
        carrier_network_changed(ccarrier)
    }
    
    /// Pull the offline (Express) mailbox now, on every configured Express
    /// node, instead of waiting for the regular pull timer (minutes). For an
    /// app that learns out of band that mail is waiting: a doorbell frame, a
    /// push. Safe from any thread. It only queues the pull; messages and
    /// friend requests arrive through the usual delegate callbacks. Calls are
    /// coalesced (the pull in progress plus at most one queued), so calling it
    /// for every notification is fine.
    ///
    /// - Throws: CarrierError: `IllegalState` on a killed instance, the
    ///   SDK's "not exist" error when no Express node is configured.
    @objc(expressPullNow:)
    public func expressPullNow() throws {
        objc_sync_enter(self)
        defer { objc_sync_exit(self) }
        guard !didKill, let ccarrier = ccarrier else { throw CarrierError.IllegalState }
        let result = carrier_express_pull_now(ccarrier)
        guard result >= 0 else {
            let errno = getErrorCode()
            Log.e(Carrier.TAG, "Express pull now error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
    }

    /// A few lines about offline messages, for diagnostics: per Express node
    /// the watermark (newest timestamp acknowledged) and the last good pull;
    /// how many friends' messages the core keeps until the app has them, and
    /// how many it holds for senders who are not friends yet.
    ///
    /// - Throws: CarrierError (no Express node configured, or killed)
    @objc(getExpressStatus:)
    public func getExpressStatus() throws -> String {
        objc_sync_enter(self)
        defer { objc_sync_exit(self) }
        guard !didKill, let ccarrier = ccarrier else { throw CarrierError.IllegalState }
        var buf = [Int8](repeating: 0, count: 2048)
        let result = carrier_get_express_status(ccarrier, &buf, buf.count)
        guard result >= 0 else {
            let errno = getErrorCode()
            Log.e(Carrier.TAG, "Express status error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        return String(cString: buf)
    }

    /// Get current user's friend list
    ///
    /// - Returns: The list of friend information
    //
    /// - Throws: CarrierError
    @objc(getFriends:)
    public func getFriends() throws -> [CarrierFriendInfo] {
        
        let cb: CFriendsIterateCallback = { (cinfo, ctxt) in
            if cinfo != nil {
                let cFriendInfo = cinfo!.assumingMemoryBound(to: CFriendInfo.self).pointee
                let info = convertCFriendInfoToCarrierFriendInfo(cFriendInfo)
                ctxt!.assumingMemoryBound(to: [CarrierFriendInfo].self)
                    .pointee.append(info)
            }
            return true
        }
        
        var friends = [CarrierFriendInfo]()
        let result = withUnsafeMutablePointer(to: &friends) { (ptr) -> Int32 in
            let cctxt = UnsafeMutableRawPointer(ptr)
            return carrier_get_friends(ccarrier, cb, cctxt)
        }
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Get current user's friends error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        Log.d(Carrier.TAG, "Current user's friends listed below: +++>>")
        for friend in friends {
            Log.d(Carrier.TAG, "\(friend)");
        }
        Log.d(Carrier.TAG, "<<+++")
        
        return friends
    }
    
    /// Get specified friend information.
    ///
    /// - Parameter friendId: The user identifier of friend
    ///
    /// - Returns: The friend information to user `friendId`
    ///
    /// - Throws: CarrierError
    @objc(getFriendInfoForFriend:error:)
    public func getFriendInfo(_ friendId: String) throws ->CarrierFriendInfo {
        var cinfo = CFriendInfo()
        let result = friendId.withCString { (cfriendId) -> Int32 in
            return carrier_get_friend_info(ccarrier, cfriendId, &cinfo)
        }
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Get infos of friend \(friendId) error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        let info = convertCFriendInfoToCarrierFriendInfo(cinfo)
        Log.d(Carrier.TAG, "The infos of friend \(friendId): \(info)")
        return info
    }
    
    /// Set the label of the specified friend.
    ///
    /// The label of a friend is a private alias name for current user. 
    /// It can be seen by current user only, and has no impact to the target 
    /// friend itself.
    ///
    /// - Parameters:
    ///   - friendId: the friend's user identifier
    ///   - newLabel: the new label of specified friend
    ///
    /// - Throws: CarrierError
    @objc(setLabelForFriend:withLabel:error:)
    public func setFriendLabel(forFriend friendId: String, newLabel: String) throws {
        
        let result = friendId.withCString { (cfriendId) in
            return newLabel.withCString { (clabel) in
                return carrier_set_friend_label(ccarrier, cfriendId, clabel);
            }
        }
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Set friend \(friendId)'s label error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        Log.d(Carrier.TAG, "Friend \(friendId)'s label changed -> \(newLabel)")
    }
    
    /// Check if the user ID is friend.
    ///
    /// - Parameter userId: The userId to check
    ///
    /// - Returns: True if the user is friend, otherwise false
    @objc(isFriendWithUser:)
    public func isFriend(with userId: String) -> Bool {
        return userId.withCString { (ptr) -> Bool in
            return Bool(carrier_is_friend(ccarrier, ptr))
        }
    }
    
    /// Attempt to add friend by sending a new friend request.
    ///
    /// This function will add a new friend with specific address, and then
    /// send a friend request to the target node.
    ///
    /// - Parameters:
    ///   - userId: The target user id
    ///   - hello: PIN for target user, or any application defined
    ///            content.
    ///
    /// - Throws: CarrierError
    @objc(addFriendWith:withGreeting:error:)
    public func addFriend(with userId: String,
                          withGreeting hello: String) throws {
        
        Log.d(Carrier.TAG, "Begin to add be friend with user \(userId)" +
            "by sending friend request with hello: \(hello) to \(userId)")
        
        let result = userId.withCString { (cuserId) in
            return hello.withCString { (chello) in
                return carrier_add_friend(ccarrier, cuserId, chello)
            }
        }
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Send friend request to user \(userId)" +
                " error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        Log.d(Carrier.TAG, "Sended a friend request to user \(userId).")
    }
    
    /// Accept the friend request.
    ///
    /// This function is used to add a friend in response to a friend request.
    ///
    /// - Parameters:
    ///   - userId: The user id who want be friend with current user
    ///
    /// - Throws: CarrierError
    @objc(acceptFriend:error:)
    public func acceptFriend(with userId: String) throws {
        
        let result = userId.withCString { (cuserId) -> Int32 in
            return carrier_accept_friend(ccarrier, cuserId)
        }
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Accept user \(userId) as be friend " +
                "error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        Log.d(Carrier.TAG, "Accepted user \(userId) as friend.")
    }
    
    /// Remove friendship with the specified friend.
    ///
    /// If all correct, Carrier network will clean the friend relationship,
    /// and send friend removed message to both.
    ///
    /// - Parameter friendId: The target user id to remove friendship.
    ///
    /// - Throws: CarrierError
    @objc(removeFriend:error:)
    public func removeFriend(_ friendId: String) throws {
        let result = friendId.withCString { (cfriendId) -> Int32 in
            return carrier_remove_friend(ccarrier, cfriendId)
        }
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Remove friend \(friendId) error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        Log.d(Carrier.TAG, "Friend \(friendId) was removed")
    }

    /// The reason for a receipt: nil unless `status` is `.Error`. `errorCode`
    /// is read only then, and must be called inside the native callback.
    internal static func receiptError(status: Int, errorCode: () -> Int) -> CarrierError? {
        guard status == CarrierReceiptState.Error.rawValue else { return nil }
        return CarrierError.FromErrorCode(errno: errorCode())
    }

    /// Send a message to a friend with receipt.
    ///
    /// The message length may not exceed ELA_MAX_BULK_MESSAGE_LEN. Larger messages
    /// must be split by application and sent as separate fragments. Other carrier
    /// nodes can reassemble the fragments.
    ///
    /// - Parameters:
    ///   - target: The target id
    ///   - msg: The message content defined by application.
    ///   - responseHandler: The user context in callback.
    ///
    /// - returns: Return the message identifier which would be used for handler to  invoke receipt notification.
    /// - Throws: CarrierError
    public func sendFriendMessage(to target: String,
                                        withMessage msg: String,
                                        responseHandler: @escaping CarrierFriendMessageReceiptResponseHandler) throws -> UInt32 {
        try sendFriendMessage(to: target, withMessage: msg,
                              receiptHandler: { msgid, status, _ in responseHandler(msgid, status) })
    }

    /// `sendFriendMessage(to:withMessage:responseHandler:)` whose receipt also
    /// carries the reason for an `.Error` state, e.g. `isNotFriend` when the
    /// recipient's mailbox refused it (native v6.2.0 `ERROR_NOT_FRIEND`).
    public func sendFriendMessage(to target: String,
                                  withMessage msg: String,
                                  receiptHandler responseHandler: @escaping CarrierFriendMessageReceiptErrorHandler) throws -> UInt32 {
        var msgid: UInt32 = 0

        guard msg.count <= ELA_MAX_APP_BULKMSG_LEN else {
            throw CarrierError.InvalidArgument
        }
        let cb: CFriendMessageReceiptCallback = { (cmsgid, cstatus, cctxt) in

            let ectxt = Unmanaged<AnyObject>.fromOpaque(cctxt!)
                .takeRetainedValue() as! [AnyObject?]

            let handler = ectxt[1] as! CarrierFriendMessageReceiptErrorHandler

            let msgid = UInt32(cmsgid)
            let status = Int(cstatus)
            // The reason is only valid here, on the thread that runs the
            // callback, right after the core set it (carrier.c
            // handle_offline_message_receipt_cb).
            let error = Carrier.receiptError(status: status, errorCode: getErrorCode)
            if let error = error {
                Log.e(Carrier.TAG, "msgid: \(msgid) send message with receipt error: 0x%X", error.errorCode)
            }
            let receipt = CarrierReceiptState(rawValue: status)!
            handler(msgid, receipt, error)
        }

        let econtext: [AnyObject?] = [self, responseHandler as AnyObject]
        let unmanaged = Unmanaged.passRetained(econtext as AnyObject)
        let cctxt = unmanaged.toOpaque()

        Log.d(Carrier.TAG, "\(target) send message with receipt with")

        let result = target.withCString { (cto) -> Int32 in
            return msg.withCString { (cdata) -> Int32 in
                let len = msg.utf8CString.count
                return carrier_send_friend_message(ccarrier, cto, cdata, len, &msgid, cb, cctxt)
            }
        }

        guard result >= 0 else {
            unmanaged.release()
            let errno = getErrorCode()
            Log.e(Carrier.TAG, "send message with receipt to \(target) error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }

        Log.d(Carrier.TAG, "send message with receipt to \(target).")
        return msgid
    }

    /// Send a message to a friend with receipt.
    ///
    /// The message length may not exceed ELA_MAX_BULK_MESSAGE_LEN. Larger messages
    /// must be split by application and sent as separate fragments. Other carrier
    /// nodes can reassemble the fragments.
    ///
    /// - Parameters:
    ///   - target: The target id
    ///   - msg: The message content defined by application.
    ///   - responseHandler: The user context in callback.
    ///
    /// - returns: Return the message identifier which would be used for handler to  invoke receipt notification.
    /// - Throws: CarrierError
    /// Send a message over the live session only. It is never parked on an
    /// Express node (not when the friend is offline, nor later for want of a
    /// receipt) and no receipt is reported. For frames tied to a live session,
    /// such as file-transfer offers, data and replies.
    ///
    /// - Throws: CarrierError, e.g. when the friend is not connected.
    public func sendFriendMessageLive(to target: String, withMessage msg: Data) throws {
        guard msg.count <= ELA_MAX_APP_BULKMSG_LEN else {
            throw CarrierError.InvalidArgument
        }
        let result = target.withCString { (cto) -> Int32 in
            msg.withUnsafeBytes { (raw) -> Int32 in
                carrier_send_friend_message_live(ccarrier, cto,
                                                 raw.baseAddress?.assumingMemoryBound(to: Int8.self), msg.count)
            }
        }
        guard result >= 0 else {
            throw CarrierError.FromErrorCode(errno: getErrorCode())
        }
    }

    public func sendFriendMessage(to target: String,
                                        withMessage msg: Data,
                                        responseHandler: @escaping CarrierFriendMessageReceiptResponseHandler) throws -> UInt32 {
        try sendFriendMessage(to: target, withMessage: msg,
                              receiptHandler: { msgid, status, _ in responseHandler(msgid, status) })
    }

    /// The Data variant of `sendFriendMessage(to:withMessage:receiptHandler:)`.
    public func sendFriendMessage(to target: String,
                                  withMessage msg: Data,
                                  receiptHandler responseHandler: @escaping CarrierFriendMessageReceiptErrorHandler) throws -> UInt32 {
        var msgid: UInt32 = 0

        guard msg.count <= ELA_MAX_APP_BULKMSG_LEN else {
            throw CarrierError.InvalidArgument
        }
        
        let cb: CFriendMessageReceiptCallback = { (cmsgid, cstatus, cctxt) in

            let ectxt = Unmanaged<AnyObject>.fromOpaque(cctxt!)
                .takeRetainedValue() as! [AnyObject?]

            let handler = ectxt[1] as! CarrierFriendMessageReceiptErrorHandler

            let msgid = UInt32(cmsgid)
            let status = Int(cstatus)
            // The reason is only valid here, on the thread that runs the
            // callback, right after the core set it (carrier.c
            // handle_offline_message_receipt_cb).
            let error = Carrier.receiptError(status: status, errorCode: getErrorCode)
            if let error = error {
                Log.e(Carrier.TAG, "msgid: \(msgid) send message with receipt error: 0x%X", error.errorCode)
            }
            let receipt = CarrierReceiptState(rawValue: status)!
            handler(msgid, receipt, error)
        }

        let econtext: [AnyObject?] = [self, responseHandler as AnyObject]
        let unmanaged = Unmanaged.passRetained(econtext as AnyObject)
        let cctxt = unmanaged.toOpaque()

        Log.d(Carrier.TAG, "\(target) send message with receipt with")

        let result = target.withCString { (cto) -> Int32 in
            return msg.withUnsafeBytes { (cdata) -> Int32 in
                return carrier_send_friend_message(ccarrier, cto, cdata, msg.count, &msgid, cb, cctxt)
            }
        }

        guard result >= 0 else {
            unmanaged.release()
            let errno = getErrorCode()
            Log.e(Carrier.TAG, "send message with receipt to \(target) error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }

        Log.d(Carrier.TAG, "send message with receipt to \(target).")
        
        return msgid
    }
    
    /// Send a message to a friend with receipt.
    ///
    /// The message length may not exceed ELA_MAX_BULK_MESSAGE_LEN. Larger messages
    /// must be split by application and sent as separate fragments. Other carrier
    /// nodes can reassemble the fragments.
    ///
    /// - Parameters:
    ///   - target: The target id
    ///   - msg: The message content defined by application.
    ///   - responseHandler: The user context in callback.
    /// - returns: Return the message identifier which would be used for handler to  invoke receipt notification.
    /// - Throws: CarrierError
    @objc(sendFriendMessage:messageString:responseHandler:error:)
    public func sendFriendMessage(to target: String,
                                  withMessage msg: String,
                                  responseHandler: @escaping CarrierFriendMessageReceiptResponseHandler) throws -> NSNumber {
        let msgid: UInt32 = try sendFriendMessage(to: target, withMessage: msg, responseHandler: responseHandler)

        return NSNumber(value: msgid)
    }

    @objc(sendFriendMessage:messageData:responseHandler:error:)
    public func sendFriendMessage(to target: String,
                                  withMessage msg: Data,
                                  responseHandler: @escaping CarrierFriendMessageReceiptResponseHandler) throws -> NSNumber {
        let msgid: UInt32 = try sendFriendMessage(to: target, withMessage: msg, responseHandler: responseHandler)
        
        return NSNumber(value: msgid)
    }
    
    /// Send invite request to the specified friend
    ///
    /// Application can attach the application defined data with in the invite
    /// request, and the data will send to target friend.
    ///
    /// - Parameters:
    ///   - target: The target id
    ///   - data: The application defined data send to target user
    ///   - responseHandler: The callback to receive invite reponse
    ///
    /// - Throws: CarrierError
    @objc(sendInviteFriendRequest:data:responseHandler:error:)
    public func sendInviteFriendRequest(to target: String,
                                        withData data: String,
                                        responseHandler: @escaping CarrierFriendInviteResponseHandler) throws {
        
        let cb: CFriendInviteResponseCallback = {
            
            (_, cfrom, _, cstatus, creason, cdata, clen, cctxt) in
            
            let ectxt = Unmanaged<AnyObject>.fromOpaque(cctxt!)
                .takeRetainedValue() as! [AnyObject?]
            
            let carrier = ectxt[0] as! Carrier
            let handler = ectxt[1] as! CarrierFriendInviteResponseHandler
            
            let from = String(cString: cfrom!)
            let status = Int(cstatus)
            var reason: String? = nil
            var _data : String? = nil
            
            if status != 0 {
                reason = String(cString: creason!)
            } else {
                _data = String(cString: cdata!)
            }
            
            handler(carrier, from, status, reason, _data)
        }
        
        let econtext: [AnyObject?] = [self, responseHandler as AnyObject]
        let unmanaged = Unmanaged.passRetained(econtext as AnyObject)
        let cctxt = unmanaged.toOpaque()
        
        Log.d(Carrier.TAG, "Begin to invite friend to \(target) with greet data" +
            " \(data)")
        
        let result = target.withCString { (cto) -> Int32 in
            return data.withCString { (cdata) -> Int32 in
                let len = data.utf8CString.count
                return carrier_invite_friend(ccarrier, cto, nil, cdata, len, cb, cctxt)
            }
        }
        
        guard result >= 0 else {
            unmanaged.release()
            let errno = getErrorCode()
            Log.e(Carrier.TAG, "Invite friend to \(target) error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        Log.d(Carrier.TAG, "Sended friend invite request to \(target).")
    }

    /// Reply the friend invite request.
    ///
    /// This function will send a invite response to friend.
    ///
    /// - Parameters:
    ///   - target: The id(userid@nodeid) who send invite request
    ///   - status: The status code of the response
    ///             0 is on success, otherse is error
    ///   - reason: The error message if status is error, or nil if success
    ///   - data: The application defined data send to target user.
    ///           If the status is error, this will be ignored.
    ///
    /// - Throws:   CarrierError
    @objc(replyFriendInviteRequest:status:resson:data:error:)
    public func replyFriendInviteRequest(to target: String,
                                         withStatus status: Int,
                                         reason: String?,
                                         data: String?) throws {
        
        if status == 0 && data == nil {
            throw CarrierError.InvalidArgument
        }
        
        if status != 0 && reason == nil {
            throw CarrierError.InvalidArgument
        }
        
        if status == 0 {
            Log.d(Carrier.TAG, "Begin to confirm friend invite request to" +
                "\(target) with data: \(data!)")
        } else {
            Log.d(Carrier.TAG, "Begin to refuse friend invite request to" +
                "\(target) with status: \(status) and reason: \(reason!)")
        }
        
        let result = target.withCString { (cto) -> Int32 in
            var creason: UnsafeMutablePointer<Int8>?
            var cdata: UnsafeMutablePointer<Int8>?
            var len: Int = 0
            
            if status != 0 {
                creason = reason!.withCString() { (ptr) in
                    return strdup(ptr)
                }
            } else {
                cdata = data!.withCString() { (ptr) in
                    return strdup(ptr)
                }
                
                len = data!.utf8CString.count
            }
            
            defer {
                if creason != nil {
                    free(creason)
                }
                if cdata != nil {
                    free(cdata)
                }
            }
            
            return carrier_reply_friend_invite(ccarrier, cto, nil, CInt(status),
                                           creason, cdata, len)
        }
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Reply friend invite to \(target) error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        Log.d(Carrier.TAG, "Sended reply to friend invite request to \(target)")
    }
    
    /// New a group with specified delegate.
    ///
    /// - Parameters:
    ///     - delegate: The delegate attached to the new group.
    ///
    /// - Returns:
    ///     - The new group.
    ///
    /// - Throws:
    ///     CarrierError
    ///
    @objc(createGroup:)
    public func createGroup() throws -> CarrierGroup {
        let len  = Carrier.MAX_ID_LEN + 1
        var data = Data(count: len);
        
        let result = data.withUnsafeMutableBytes() {
            (ptr: UnsafeMutablePointer<Int8>) -> Int32 in
            return carrier_new_group(ccarrier, ptr, len)
        }
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "New group error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        let groupid = data.withUnsafeBytes() {
            (ptr: UnsafePointer<Int8>) -> String in
            return String(cString: ptr)
        }
        
        let group = CarrierGroup(ccarrier, groupid, self.delegate!)
        groups[groupid] = group
        return group
    }
    
    /// Join a group with specific cookie information.
    ///
    /// This function should be called only if application received a group
    /// invitation from remote friend.
    ///
    /// - Parameters:
    ///     - friendId: The friend who send a group invitation
    ///     - cookie:   The cookie information to join group
    ///     - delegate: The delegate to the new group
    ///
    /// - Returns:
    ///     The new group instance.
    ///
    /// - Throws:
    ///     CarrierError
    ///
    @objc(joinGroupCreatedBy:withCookie:error:)
    public func joinGroup(createdBy friendId: String, withCookie cookie: Data) throws -> CarrierGroup {
        
        let len  = Carrier.MAX_ID_LEN + 1
        var data = Data(count: len);
        
        let result = friendId.withCString { (cfriendid) -> Int32 in
            return cookie.withUnsafeBytes { (ccookie: UnsafePointer<Int8>) -> Int32 in
                return data.withUnsafeMutableBytes()  {
                    (cdata: UnsafeMutablePointer<Int8>) -> Int32 in
                    return carrier_group_join(ccarrier, cfriendid, ccookie,
                                          cookie.count, cdata, len)
                }
            }
        }
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "New group error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        let groupid = data.withUnsafeBytes() {
            (ptr: UnsafePointer<Int8>) -> String in
            return String(cString: ptr)
        }
        
        let group = CarrierGroup(ccarrier, groupid, self.delegate!)
        groups[groupid] = group
        return group
    }
    
    /// Leave from a specified group.
    ///
    /// - Parameters:
    ///     - group: The specified group to leave from.
    ///
    /// - Throws:
    ///     CarrierError
    ///
    @objc(leaveGroup:error:)
    public func leaveGroup(from group: CarrierGroup) throws {
        let groupid = group.getId()
        
        let result = groupid.withCString() { (ptr) in
            return carrier_leave_group(ccarrier, ptr)
        }
        
        guard result >= 0 else {
            let errno: Int = getErrorCode()
            Log.e(Carrier.TAG, "Leave group \(groupid) error: 0x%X", errno)
            throw CarrierError.FromErrorCode(errno: errno)
        }
        
        groups.removeValue(forKey: groupid)
        group.leave()
    }
    
    /// Get groups in the Carrier instance.
    ///
    /// - Returns:
    ///     The array of CarrierGroup instances.
    ///
    /// - Throws:
    ///     CarrierError
    ///
    @objc(getGroups:)
    public func getGroups() throws -> [CarrierGroup] {
        var tempGroups = [CarrierGroup]()
        tempGroups.append(contentsOf: self.groups.values)
        return tempGroups
    }
}
