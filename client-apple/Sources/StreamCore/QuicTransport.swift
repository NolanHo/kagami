import Foundation
import Network
import Security
import CryptoKit

public struct ConnectionConfig: Sendable {
    public let host: String
    public let port: UInt16
    public let expectedFingerprint: String?
    public let allowInsecure: Bool
    public let clientName: String

    public init(
        host: String,
        port: UInt16 = 48910,
        expectedFingerprint: String? = nil,
        allowInsecure: Bool = true,
        clientName: String = "kagami-macos"
    ) {
        self.host = host
        self.port = port
        self.expectedFingerprint = expectedFingerprint
        self.allowInsecure = allowInsecure
        self.clientName = clientName
    }
}

/// Pure-Apple QUIC transport using `Network.framework` (`NWConnectionGroup` + `NWMultiplexGroup`).
/// Zero C/Rust FFI — runs identically on macOS, iOS, and iPadOS.
public final class QuicTransport {
    private let config: ConnectionConfig
    private let queue = DispatchQueue(label: "dev.kagami.quic", qos: .userInteractive)

    private var group: NWConnectionGroup?
    private var controlConn: NWConnection?
    private var inputConn: NWConnection?
    private var pingTimer: DispatchSourceTimer?

    public var onStateChange: ((String, Bool) -> Void)?
    public var onPeerFingerprint: ((String) -> Void)?
    public var onWelcome: ((WelcomeMessage) -> Void)?
    public var onRttSampleMs: ((Double) -> Void)?
    public var onVideoFrame: ((VideoFrameHeader, Data) -> Void)?

    public init(config: ConnectionConfig) {
        self.config = config
    }

    public func connect() {
        let quicOptions = NWProtocolQUIC.Options(alpn: [KagamiProtocol.alpn])
        quicOptions.direction = .bidirectional
        quicOptions.initialMaxStreamsBidirectional = 16
        quicOptions.initialMaxStreamsUnidirectional = 512
        quicOptions.initialMaxData = 16 * 1024 * 1024
        quicOptions.initialMaxStreamDataUnidirectional = 8 * 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalLocal = 1 * 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalRemote = 1 * 1024 * 1024

        let expectedFp = config.expectedFingerprint?.uppercased()
        let allowInsecure = config.allowInsecure
        sec_protocol_options_set_verify_block(
            quicOptions.securityProtocolOptions,
            { [weak self] _, secTrust, completion in
                let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                var peerFp = ""
                if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                   let leaf = chain.first {
                    let der = SecCertificateCopyData(leaf) as Data
                    let digest = SHA256.hash(data: der)
                    peerFp = digest.map { String(format: "%02X", $0) }.joined(separator: ":")
                    self?.onPeerFingerprint?(peerFp)
                }

                if let expected = expectedFp, !expected.isEmpty {
                    completion(peerFp == expected)
                } else {
                    completion(allowInsecure)
                }
            },
            queue
        )

        let params = NWParameters(quic: quicOptions)
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(config.host),
            port: NWEndpoint.Port(rawValue: config.port) ?? 48910
        )

        let multiplex = NWMultiplexGroup(to: endpoint)
        let grp = NWConnectionGroup(with: multiplex, using: params)
        self.group = grp

        grp.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .waiting(let err):
                self.onStateChange?("Waiting: \(err.localizedDescription)", false)
            case .ready:
                self.onStateChange?("Connected", true)
                self.openControlAndInputStreams()
            case .failed(let err):
                self.onStateChange?("Failed: \(err.localizedDescription)", false)
            case .cancelled:
                self.onStateChange?("Disconnected", false)
            default:
                break
            }
        }

        // Accept Host-initiated unidirectional video / lossless refinement streams (0x10)
        grp.newConnectionHandler = { [weak self] incoming in
            guard let self else { return }
            incoming.start(queue: self.queue)
            self.readVideoUniStream(incoming)
        }

        onStateChange?("Connecting to \(config.host):\(config.port)...", false)
        grp.start(queue: queue)
    }

    public func disconnect() {
        pingTimer?.cancel()
        pingTimer = nil
        controlConn?.cancel()
        inputConn?.cancel()
        group?.cancel()
        controlConn = nil
        inputConn = nil
        group = nil
    }

    public func sendInput(_ packet: InputPacket) {
        let payload = packet.encode()
        queue.async { [weak self] in
            self?.inputConn?.send(content: payload, completion: .idempotent)
        }
    }

    public func requestKeyframe(reason: String = "client_request") {
        struct Msg: Encodable { let type = "request_keyframe"; let reason: String }
        sendControl(Msg(reason: reason))
    }

    public func setLosslessRefinement(enabled: Bool) {
        struct Msg: Encodable { let type = "set_lossless_refinement"; let enabled: Bool }
        sendControl(Msg(enabled: enabled))
    }

    private func sendControl<T: Encodable>(_ msg: T) {
        guard let framed = try? frameControlJSON(msg) else { return }
        queue.async { [weak self] in
            self?.controlConn?.send(content: framed, completion: .idempotent)
        }
    }

    private func openControlAndInputStreams() {
        guard let grp = group else { return }

        // 1. Control bidirectional stream (0x01)
        let ctrlOpts = NWProtocolQUIC.Options(alpn: [KagamiProtocol.alpn])
        ctrlOpts.direction = .bidirectional
        if let ctrl = NWConnection(from: grp, using: ctrlOpts) {
            self.controlConn = ctrl
            ctrl.start(queue: queue)
            var initPayload = Data([KagamiProtocol.streamControl])
            if let hello = try? frameControlJSON(HelloMessage(clientName: config.clientName)) {
                initPayload.append(hello)
            }
            ctrl.send(content: initPayload, completion: .idempotent)
            readNextControlMessage(on: ctrl)
            startPingLoop()
        }

        // 2. Input bidirectional stream (0x02)
        let inpOpts = NWProtocolQUIC.Options(alpn: [KagamiProtocol.alpn])
        inpOpts.direction = .bidirectional
        if let inp = NWConnection(from: grp, using: inpOpts) {
            self.inputConn = inp
            inp.start(queue: queue)
            inp.send(content: Data([KagamiProtocol.streamInput]), completion: .idempotent)
        }
    }

    private func startPingLoop() {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .seconds(1))
        timer.setEventHandler { [weak self] in
            struct Ping: Encodable { let type = "ping"; let client_ts_us: UInt64 }
            let nowUs = UInt64(Date().timeIntervalSince1970 * 1_000_000.0)
            self?.sendControl(Ping(client_ts_us: nowUs))
        }
        timer.resume()
        self.pingTimer = timer
    }

    private func readNextControlMessage(on conn: NWConnection) {
        readExact(on: conn, count: 4) { [weak self] lenData in
            guard let self, let lenData else { return }
            let len = lenData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
            guard len > 0 && len <= 1024 * 1024 else { return }
            self.readExact(on: conn, count: Int(len)) { [weak self] body in
                guard let self, let body else { return }
                self.handleControlBody(body)
                self.readNextControlMessage(on: conn)
            }
        }
    }

    private func handleControlBody(_ body: Data) {
        let decoder = JSONDecoder()
        guard let env = try? decoder.decode(ControlEnvelope.self, from: body) else { return }
        switch env.type {
        case "welcome":
            if let w = try? decoder.decode(WelcomeMessage.self, from: body) {
                onWelcome?(w)
            }
        case "pong":
            if let sentUs = env.client_ts_us {
                let nowUs = UInt64(Date().timeIntervalSince1970 * 1_000_000.0)
                if nowUs >= sentUs {
                    onRttSampleMs?(Double(nowUs - sentUs) / 1000.0)
                }
            }
        default:
            break
        }
    }

    private func readVideoUniStream(_ conn: NWConnection) {
        readExact(on: conn, count: KagamiProtocol.videoHeaderLen) { [weak self] hdrData in
            guard let self, let hdrData,
                  let header = VideoFrameHeader.parse(hdrData),
                  header.payloadLen > 0,
                  header.payloadLen <= 16 * 1024 * 1024 else {
                conn.cancel()
                return
            }
            self.readExact(on: conn, count: Int(header.payloadLen)) { [weak self] payload in
                defer { conn.cancel() }
                guard let self, let payload else { return }
                self.onVideoFrame?(header, payload)
            }
        }
    }

    private func readExact(
        on conn: NWConnection,
        count: Int,
        accumulated: Data = Data(),
        completion: @escaping (Data?) -> Void
    ) {
        let remaining = count - accumulated.count
        if remaining <= 0 {
            completion(accumulated)
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] data, _, isComplete, error in
            if error != nil {
                completion(nil)
                return
            }
            var next = accumulated
            if let data {
                next.append(data)
            }
            if next.count >= count {
                completion(next)
            } else if isComplete {
                completion(nil)
            } else {
                self?.readExact(on: conn, count: count, accumulated: next, completion: completion)
            }
        }
    }
}
