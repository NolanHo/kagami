import Foundation
import AVFoundation
import AudioToolbox

/// Low-latency native Apple Opus audio player using `AudioToolbox` (`kAudioFormatOpus`)
/// + `AVAudioEngine` — zero external C libraries, works on macOS, iOS, and iPadOS.
public final class KagamiAudioPlayer {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var converter: AudioConverterRef?
    private var pcmFormat: AVAudioFormat?
    private var channelCount: UInt32 = 2
    private var framesPerPacket: UInt32 = 960
    private var started = false
    private let lock = NSLock()
    private var queuedBuffers = 0

    public init() {}

    deinit {
        stop()
    }

    public func configure(sampleRate: UInt32, channels: UInt8, frameMs: UInt16) {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()

        let sr = Double(sampleRate > 0 ? sampleRate : 48_000)
        let ch = UInt32(channels > 0 ? channels : 2)
        let fpp = UInt32(sr * Double(max(frameMs, 10)) / 1000.0)
        self.channelCount = ch
        self.framesPerPacket = fpp

        // AVAudioEngine mixer requires standard non-interleaved Float32 PCM
        guard let fmt = AVAudioFormat(
            standardFormatWithSampleRate: sr,
            channels: AVAudioChannelCount(ch)
        ) else {
            NSLog("KagamiAudioPlayer: failed to create standard AVAudioFormat")
            return
        }
        self.pcmFormat = fmt

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: sr,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: fpp,
            mBytesPerFrame: 0,
            mChannelsPerFrame: ch,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var outDesc = fmt.streamDescription.pointee

        var conv: AudioConverterRef?
        let st = AudioConverterNew(&inDesc, &outDesc, &conv)
        guard st == noErr, let conv else {
            NSLog("KagamiAudioPlayer: AudioConverterNew failed (\(st))")
            return
        }
        self.converter = conv

        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: fmt)
        do {
            try engine.start()
            playerNode.play()
            started = true
        } catch {
            NSLog("KagamiAudioPlayer: AVAudioEngine start failed: \(error)")
            engine.detach(playerNode)
            AudioConverterDispose(conv)
            self.converter = nil
        }
    }

    public func enqueueOpusPacket(_ opusData: Data) {
        lock.lock()
        guard started, let conv = converter, let fmt = pcmFormat else {
            lock.unlock()
            return
        }
        // Keep latency tight (< 100ms): drop excess if Wi-Fi jitter bursts
        if queuedBuffers > 5 {
            lock.unlock()
            return
        }
        let fpp = framesPerPacket
        let ch = channelCount
        lock.unlock()

        guard let pcmBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: fpp) else { return }

        final class DecodeCtx {
            let data: Data
            let channels: UInt32
            var consumed = false
            var packetDesc: AudioStreamPacketDescription
            init(data: Data, channels: UInt32, frames: UInt32) {
                self.data = data
                self.channels = channels
                self.packetDesc = AudioStreamPacketDescription(
                    mStartOffset: 0,
                    mVariableFramesInPacket: frames,
                    mDataByteSize: UInt32(data.count)
                )
            }
        }

        let ctx = DecodeCtx(data: opusData, channels: ch, frames: fpp)
        let unmanaged = Unmanaged.passRetained(ctx)
        defer { unmanaged.release() }

        let inputProc: AudioConverterComplexInputDataProc = {
            _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
            guard let inUserData else { return -1 }
            let c = Unmanaged<DecodeCtx>.fromOpaque(inUserData).takeUnretainedValue()
            if c.consumed {
                ioNumberDataPackets.pointee = 0
                return 0
            }
            c.consumed = true
            ioNumberDataPackets.pointee = 1
            c.data.withUnsafeBytes { raw in
                ioData.pointee.mNumberBuffers = 1
                ioData.pointee.mBuffers.mNumberChannels = c.channels
                ioData.pointee.mBuffers.mDataByteSize = UInt32(c.data.count)
                ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: raw.baseAddress)
            }
            if let outDesc = outDataPacketDescription {
                outDesc.pointee = withUnsafeMutablePointer(to: &c.packetDesc) { $0 }
            }
            return noErr
        }

        var outPackets = fpp
        let status = AudioConverterFillComplexBuffer(
            conv,
            inputProc,
            unmanaged.toOpaque(),
            &outPackets,
            pcmBuf.mutableAudioBufferList,
            nil
        )
        guard (status == noErr || status == 0) && outPackets > 0 else { return }
        pcmBuf.frameLength = outPackets

        lock.lock()
        guard started else {
            lock.unlock()
            return
        }
        queuedBuffers += 1
        lock.unlock()

        playerNode.scheduleBuffer(pcmBuf) { [weak self] in
            self?.lock.lock()
            if let self, self.queuedBuffers > 0 {
                self.queuedBuffers -= 1
            }
            self?.lock.unlock()
        }
    }

    public func stop() {
        lock.lock()
        stopLocked()
        lock.unlock()
    }

    private func stopLocked() {
        if started {
            playerNode.stop()
            engine.stop()
            engine.detach(playerNode)
            started = false
        }
        if let c = converter {
            AudioConverterDispose(c)
            converter = nil
        }
        queuedBuffers = 0
    }
}
