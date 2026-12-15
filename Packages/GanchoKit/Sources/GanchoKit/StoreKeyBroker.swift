#if os(macOS)
    import Darwin
    import Foundation
    import Security

    /// Verifies that a local process connecting to ``StoreKeyBrokerServer`` is
    /// an authorized Gancho binary running as the same user.
    public protocol StoreKeyPeerVerifier: Sendable {
        func isAuthorized(clientDescriptor: Int32) -> Bool
    }

    /// Production peer verifier: checks kernel peer credentials (`LOCAL_PEERCRED`)
    /// and the process's kernel audit token (`LOCAL_PEERTOKEN`) via Security.framework
    /// (`SecCodeCopyGuestWithAttributes` + `SecCodeCheckValidity`), eliminating
    /// PID-reuse races. Fails closed when the host build has no signing Team ID.
    public struct SystemStoreKeyPeerVerifier: StoreKeyPeerVerifier, Sendable {
        static let cliIdentifier = "com.johnny4young.gancho.cli"
        // Development builds accept development-signed peers so local runs work.
        #if DEBUG
            public static let enforcesReleaseSigningByDefault = false
        #else
            public static let enforcesReleaseSigningByDefault = true
        #endif

        private let hostTeamID: String?
        private let enforcesReleaseSigning: Bool

        public init(
            hostTeamID: String? = SystemStoreKeyPeerVerifier.currentProcessTeamID(),
            enforcesReleaseSigning: Bool = SystemStoreKeyPeerVerifier
                .enforcesReleaseSigningByDefault
        ) {
            self.hostTeamID = hostTeamID
            self.enforcesReleaseSigning = enforcesReleaseSigning
        }

        public func isAuthorized(clientDescriptor: Int32) -> Bool {
            guard let teamID = hostTeamID, Self.isValidTeamID(teamID) else {
                // Fail closed on unsigned/ad-hoc builds so no arbitrary same-UID
                // process can read the SQLCipher key over the local socket.
                return false
            }

            guard Self.peerMatchesEffectiveUser(clientDescriptor) else { return false }

            var auditToken = audit_token_t()
            var tokenLength = socklen_t(MemoryLayout<audit_token_t>.size)
            guard
                getsockopt(
                    clientDescriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &auditToken, &tokenLength) == 0,
                tokenLength == socklen_t(MemoryLayout<audit_token_t>.size)
            else {
                return false
            }

            let tokenData = withUnsafeBytes(of: &auditToken) { Data($0) }
            let attributes = [kSecGuestAttributeAudit: tokenData] as CFDictionary
            var guestCode: SecCode?
            guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guestCode) == errSecSuccess,
                let guestCode
            else {
                return false
            }

            let requirementString = Self.requirementString(
                teamID: teamID, requiringDeveloperID: enforcesReleaseSigning)
            var requirement: SecRequirement?
            guard
                SecRequirementCreateWithString(
                    requirementString as CFString, [], &requirement) == errSecSuccess,
                let requirement
            else {
                return false
            }
            guard SecCodeCheckValidity(guestCode, [], requirement) == errSecSuccess else {
                return false
            }
            guard enforcesReleaseSigning else { return true }
            var info: CFDictionary?
            guard
                SecCodeCopySigningInformation(
                    unsafeBitCast(guestCode, to: SecStaticCode.self),
                    SecCSFlags(rawValue: kSecCSDynamicInformation), &info) == errSecSuccess,
                let status = (info as? [String: Any])?[kSecCodeInfoStatus as String] as? UInt32
            else {
                return false
            }
            return Self.isHardenedReleaseStatus(status)
        }

        /// The peer's live code-signing status must carry the hardened runtime
        /// and must not allow another process to attach (`get-task-allow`).
        static func isHardenedReleaseStatus(_ status: UInt32) -> Bool {
            let getTaskAllow: UInt32 = 0x0000_0004
            let hardenedRuntime: UInt32 = 0x0001_0000
            return status & hardenedRuntime != 0 && status & getTaskAllow == 0
        }

        static func peerMatchesEffectiveUser(_ descriptor: Int32) -> Bool {
            var cred = xucred()
            var credLength = socklen_t(MemoryLayout<xucred>.size)
            guard
                getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLength) == 0,
                credLength == socklen_t(MemoryLayout<xucred>.size),
                cred.cr_version == XUCRED_VERSION,
                cred.cr_uid == geteuid()
            else {
                return false
            }
            return true
        }

        static func isValidTeamID(_ value: String) -> Bool {
            !value.isEmpty
                && value.utf8.allSatisfy { byte in
                    (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                        || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                }
        }

        static func requirementString(teamID: String, requiringDeveloperID: Bool) -> String {
            // Developer ID Application leaf certificates carry this marker OID.
            let developerID =
                requiringDeveloperID
                ? " and certificate leaf[field.1.2.840.113635.100.6.1.13]" : ""
            return
                "anchor apple generic and identifier \"\(cliIdentifier)\" and certificate leaf[subject.OU] = \"\(teamID)\"\(developerID)"
        }

        public static func currentProcessTeamID() -> String? {
            var selfCode: SecCode?
            guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else {
                return nil
            }
            var staticCode: SecStaticCode?
            guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess,
                let staticCode
            else {
                return nil
            }
            var infoRef: CFDictionary?
            let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
            guard SecCodeCopySigningInformation(staticCode, flags, &infoRef) == errSecSuccess,
                let info = infoRef as? [String: Any]
            else {
                return nil
            }
            return info[kSecCodeInfoTeamIdentifier as String] as? String
        }
    }

    /// Owner-only Unix domain socket server hosted by `Gancho.app` so its
    /// bundled `gancho-cli` and `gancho mcp` processes can obtain the store
    /// encryption key when macOS Data Protection Keychain entitlements are not
    /// available to a standalone Mach-O CLI executable.
    public final class StoreKeyBrokerServer: @unchecked Sendable {
        public enum Failure: Error, Sendable, Equatable {
            case socketPathTooLong
            case unsafeSocketDirectory
            case socketSetupFailed(Int32)
        }

        private struct SocketIdentity: Equatable {
            let device: dev_t
            let inode: ino_t
        }

        public static let socketFilename = ".gancho-key.sock"
        static let requestToken = "GET_KEY\n"
        static let responsePrefix = "OK "
        static let errorResponse = "ERR\n"
        private static let maxSunPathBytes = 103
        private static let maxRequestBytes = 32
        private static let ioTimeoutSeconds = 2

        public let socketURL: URL
        private let keyProvider: @Sendable () -> String?
        private let peerVerifier: any StoreKeyPeerVerifier
        private let acceptQueue = DispatchQueue(
            label: "com.johnny4young.gancho.store-key-broker.accept", qos: .userInitiated)
        private let clientQueue = DispatchQueue(
            label: "com.johnny4young.gancho.store-key-broker.client",
            qos: .userInitiated,
            attributes: .concurrent)
        private let lock = NSLock()
        private var acceptSource: DispatchSourceRead?
        private var listeningDescriptor: Int32 = -1
        private var ownedSocketIdentity: SocketIdentity?
        private var isStopped = false

        public init(
            directory: URL,
            keyProvider: @escaping @Sendable () -> String?,
            peerVerifier: any StoreKeyPeerVerifier = SystemStoreKeyPeerVerifier()
        ) throws {
            let url = directory.appendingPathComponent(Self.socketFilename)
            guard url.path.utf8.count <= Self.maxSunPathBytes else {
                throw Failure.socketPathTooLong
            }
            self.socketURL = url
            self.keyProvider = keyProvider
            self.peerVerifier = peerVerifier
        }

        deinit {
            stop()
        }

        public func start() throws {
            try lock.withLock {
                guard acceptSource == nil, !isStopped else { return }
                try ensureSafeSocketDirectory()
                removeStaleSocketIfPresent()

                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                guard fd >= 0 else { throw Failure.socketSetupFailed(errno) }
                do {
                    ownedSocketIdentity = try bindAndListen(descriptor: fd)
                } catch {
                    close(fd)
                    throw error
                }

                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
                source.setEventHandler { [weak self] in
                    self?.acceptPendingConnections(listeningDescriptor: fd)
                }
                source.setCancelHandler {
                    close(fd)
                }
                listeningDescriptor = fd
                acceptSource = source
                source.resume()
            }
        }

        public func stop() {
            let (sourceToCancel, identityToRemove): (DispatchSourceRead?, SocketIdentity?) =
                lock.withLock {
                    isStopped = true
                    let source = acceptSource
                    let identity = ownedSocketIdentity
                    acceptSource = nil
                    listeningDescriptor = -1
                    ownedSocketIdentity = nil
                    return (source, identity)
                }
            sourceToCancel?.cancel()
            if let identityToRemove {
                removeOwnedSocket(matching: identityToRemove)
            }
        }

        private func ensureSafeSocketDirectory() throws {
            let parent = socketURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: parent, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            var statBuf = stat()
            guard lstat(parent.path, &statBuf) == 0,
                (statBuf.st_mode & S_IFMT) == S_IFDIR,
                statBuf.st_uid == geteuid()
            else {
                throw Failure.unsafeSocketDirectory
            }
            // Tighten permissions if the directory predated this call.
            if (statBuf.st_mode & 0o077) != 0 {
                _ = chmod(parent.path, 0o700)
            }
        }

        private func bindAndListen(descriptor: Int32) throws -> SocketIdentity {
            var flags = fcntl(descriptor, F_GETFL, 0)
            if flags >= 0 {
                flags |= O_NONBLOCK
                _ = fcntl(descriptor, F_SETFL, flags)
            }

            var address = Self.makeUnixAddress(path: socketURL.path)
            let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            // The parent directory is already owner-only (0700), so no other UID
            // can traverse into it during bind; never mutate process-wide umask.
            let bindStatus = withUnsafePointer(to: &address) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(descriptor, sockPtr, addrLen)
                }
            }
            guard bindStatus == 0 else { throw Failure.socketSetupFailed(errno) }
            guard chmod(socketURL.path, 0o600) == 0 else {
                let err = errno
                _ = unlink(socketURL.path)
                throw Failure.socketSetupFailed(err)
            }
            guard Darwin.listen(descriptor, 8) == 0 else {
                let err = errno
                _ = unlink(socketURL.path)
                throw Failure.socketSetupFailed(err)
            }
            var statBuf = stat()
            guard lstat(socketURL.path, &statBuf) == 0 else {
                let err = errno
                _ = unlink(socketURL.path)
                throw Failure.socketSetupFailed(err)
            }
            return SocketIdentity(device: statBuf.st_dev, inode: statBuf.st_ino)
        }

        private func acceptPendingConnections(listeningDescriptor: Int32) {
            while true {
                let clientFD = accept(listeningDescriptor, nil, nil)
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    return
                }
                // Accepted descriptors inherit O_NONBLOCK on macOS; switch back
                // to blocking I/O so SO_RCVTIMEO/SO_SNDTIMEO govern the handoff.
                let flags = fcntl(clientFD, F_GETFL, 0)
                if flags >= 0 {
                    _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
                }
                clientQueue.async { [weak self] in
                    guard let self else {
                        close(clientFD)
                        return
                    }
                    self.handleClient(clientFD)
                }
            }
        }

        private func handleClient(_ clientFD: Int32) {
            defer { close(clientFD) }
            Self.configureSocketIO(clientFD, timeoutSeconds: Self.ioTimeoutSeconds)

            guard
                let request = Self.readLine(from: clientFD, maxBytes: Self.maxRequestBytes),
                request == Self.requestToken,
                peerVerifier.isAuthorized(clientDescriptor: clientFD),
                let key = keyProvider(),
                KeychainPassphraseStore.isStoredKey(key)
            else {
                Self.writeAll(Self.errorResponse, to: clientFD)
                return
            }
            Self.writeAll("\(Self.responsePrefix)\(key)\n", to: clientFD)
        }

        private func removeStaleSocketIfPresent() {
            var statBuf = stat()
            guard lstat(socketURL.path, &statBuf) == 0 else { return }
            if (statBuf.st_mode & S_IFMT) == S_IFSOCK, statBuf.st_uid == geteuid() {
                _ = unlink(socketURL.path)
            }
        }

        private func removeOwnedSocket(matching identity: SocketIdentity) {
            var statBuf = stat()
            guard lstat(socketURL.path, &statBuf) == 0 else { return }
            if (statBuf.st_mode & S_IFMT) == S_IFSOCK,
                statBuf.st_dev == identity.device,
                statBuf.st_ino == identity.inode
            {
                _ = unlink(socketURL.path)
            }
        }

        static func makeUnixAddress(path: String) -> sockaddr_un {
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(path.utf8)
            withUnsafeMutableBytes(of: &address.sun_path) { rawBuffer in
                rawBuffer.initializeMemory(as: UInt8.self, repeating: 0)
                for (index, byte) in pathBytes.enumerated() where index < rawBuffer.count - 1 {
                    rawBuffer[index] = byte
                }
            }
            return address
        }

        static func configureSocketIO(_ descriptor: Int32, timeoutSeconds: Int) {
            var noSigPipe: Int32 = 1
            _ = setsockopt(
                descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
            _ = setsockopt(
                descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(
                descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                socklen_t(MemoryLayout<timeval>.size))
        }

        static func readLine(from descriptor: Int32, maxBytes: Int) -> String? {
            var collected: [UInt8] = []
            var chunk = [UInt8](repeating: 0, count: min(maxBytes, 256))
            while collected.count < maxBytes {
                let remaining = maxBytes - collected.count
                let n = read(descriptor, &chunk, min(chunk.count, remaining))
                if n < 0 {
                    if errno == EINTR { continue }
                    return nil
                }
                if n == 0 { break }
                collected.append(contentsOf: chunk.prefix(n))
                if collected.contains(UInt8(ascii: "\n")) { break }
            }
            return String(bytes: collected, encoding: .utf8)
        }

        static func writeAll(_ text: String, to descriptor: Int32) {
            let bytes = Array(text.utf8)
            var offset = 0
            while offset < bytes.count {
                let written = bytes.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return -1 }
                    return write(descriptor, base.advanced(by: offset), bytes.count - offset)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if written == 0 { return }
                offset += written
            }
        }
    }

    /// Client used by `.auxiliary` processes (`gancho` CLI and `gancho mcp`) to
    /// request the active store key from a running `Gancho.app` instance when
    /// direct Keychain access is unavailable.
    public enum StoreKeyBrokerClient {
        private static let ioTimeoutSeconds = 2

        public static func requestKey(in directory: URL) -> String? {
            let socketURL = directory.appendingPathComponent(StoreKeyBrokerServer.socketFilename)
            let pathBytes = Array(socketURL.path.utf8)
            guard pathBytes.count <= 103 else { return nil }

            // Reject symlinks or sockets owned by another user before connecting.
            var statBuf = stat()
            guard lstat(socketURL.path, &statBuf) == 0,
                (statBuf.st_mode & S_IFMT) == S_IFSOCK,
                statBuf.st_uid == geteuid()
            else {
                return nil
            }

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            StoreKeyBrokerServer.configureSocketIO(fd, timeoutSeconds: ioTimeoutSeconds)

            var address = StoreKeyBrokerServer.makeUnixAddress(path: socketURL.path)
            let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let connected = withUnsafePointer(to: &address) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, addrLen)
                }
            }
            guard connected == 0, SystemStoreKeyPeerVerifier.peerMatchesEffectiveUser(fd) else {
                return nil
            }

            StoreKeyBrokerServer.writeAll(StoreKeyBrokerServer.requestToken, to: fd)
            guard let response = StoreKeyBrokerServer.readLine(from: fd, maxBytes: 256),
                response.hasPrefix(StoreKeyBrokerServer.responsePrefix)
            else {
                return nil
            }
            let key = String(
                response.dropFirst(StoreKeyBrokerServer.responsePrefix.count)
                    .trimmingCharacters(in: .whitespacesAndNewlines))
            return KeychainPassphraseStore.isStoredKey(key) ? key : nil
        }
    }
#endif
