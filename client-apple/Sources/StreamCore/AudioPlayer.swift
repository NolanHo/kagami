// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AudioToolbox
import Foundation

/// Low-latency native Apple Opus audio player using `AudioToolbox` (`kAudioFormatOpus`)
/// + `AVAudioEngine` — zero external C libraries, works on macOS, iOS, and iPadOS.
public final class KagamiAudioPlayer {
  /// Custom non-zero status returned to AudioConverter when no more input packets
  /// are available for the current fill call (returning `noErr` with 0 packets signals
  /// permanent EOF and permanently stalls CoreAudio's Opus decoder!).
  private static let needMoreDataStatus: OSStatus = 0x6E6F6461  // 'noda'

  private let audioQueue = DispatchQueue(label: "dev.kagami.audio", qos: .userInteractive)
  private let countLock = NSLock()
  private var queuedBuffers = 0

  private let engine = AVAudioEngine()
  private let playerNode = AVAudioPlayerNode()
  private var converter: AudioConverterRef?
  private var pcmFormat: AVAudioFormat?
  private var channelCount: UInt32 = 2
  private var framesPerPacket: UInt32 = 960
  private var started = false
  private var loggedFirstNonSilent = false
  private var configObserver: NSObjectProtocol?

  public init() {
    configObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: engine,
      queue: nil
    ) { [weak self] _ in
      self?.handleAudioDeviceChange()
    }
  }

  deinit {
    if let obs = configObserver {
      NotificationCenter.default.removeObserver(obs)
    }
    stop()
  }

  private func handleAudioDeviceChange() {
    audioQueue.async { [weak self] in
      guard let self, self.started, let fmt = self.pcmFormat else { return }
      KagamiDiagLog.write("AudioEngine config changed (output device switch) -> restarting")
      self.playerNode.stop()
      self.engine.stop()
      self.engine.disconnectNodeInput(self.engine.mainMixerNode)
      self.engine.connect(self.playerNode, to: self.engine.mainMixerNode, format: fmt)
      self.engine.mainMixerNode.outputVolume = 1.0
      do {
        try self.engine.start()
        self.playerNode.play()
      } catch {
        KagamiDiagLog.write("AudioEngine restart failed: \(error.localizedDescription)")
      }
    }
  }

  public func configure(sampleRate: UInt32, channels: UInt8, frameMs: UInt16) {
    audioQueue.async { [weak self] in
      self?.configureOnQueue(sampleRate: sampleRate, channels: channels, frameMs: frameMs)
    }
  }

  private func configureOnQueue(sampleRate: UInt32, channels: UInt8, frameMs: UInt16) {
    stopOnQueue()

    let sr = Double(sampleRate > 0 ? sampleRate : 48_000)
    let ch = UInt32(channels > 0 ? channels : 2)
    let fpp = UInt32(sr * Double(max(frameMs, 10)) / 1000.0)
    self.channelCount = ch
    self.framesPerPacket = fpp
    self.loggedFirstNonSilent = false

    // AVAudioEngine mixer requires standard non-interleaved Float32 PCM
    guard
      let fmt = AVAudioFormat(
        standardFormatWithSampleRate: sr,
        channels: AVAudioChannelCount(ch)
      )
    else {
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
    engine.mainMixerNode.outputVolume = 1.0
    do {
      try engine.start()
      playerNode.play()
      started = true
      KagamiDiagLog.write("AudioConfigured \(Int(sr))Hz \(ch)ch \(frameMs)ms")
    } catch {
      KagamiDiagLog.write("AudioEngine start failed: \(error.localizedDescription)")
      NSLog("KagamiAudioPlayer: AVAudioEngine start failed: \(error)")
      engine.detach(playerNode)
      AudioConverterDispose(conv)
      self.converter = nil
    }
  }

  public func enqueueOpusPacket(_ opusData: Data) {
    guard !opusData.isEmpty else { return }
    audioQueue.async { [weak self] in
      self?.enqueueOnQueue(opusData)
    }
  }

  private func enqueueOnQueue(_ opusData: Data) {
    guard started, let conv = converter, let fmt = pcmFormat else { return }
    if !engine.isRunning {
      do {
        try engine.start()
        playerNode.play()
      } catch {
        return
      }
    } else if !playerNode.isPlaying {
      playerNode.play()
    }

    countLock.lock()
    let pending = queuedBuffers
    countLock.unlock()
    // Keep latency tight (< 120ms): drop excess if Wi-Fi jitter bursts
    if pending > 6 { return }

    let fpp = framesPerPacket
    let ch = channelCount
    guard let pcmBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: fpp) else { return }
    pcmBuf.frameLength = fpp

    final class DecodeCtx {
      let rawPtr: UnsafeMutablePointer<UInt8>
      let byteCount: UInt32
      let channels: UInt32
      let pdPtr: UnsafeMutablePointer<AudioStreamPacketDescription>
      var consumed = false

      init(data: Data, channels: UInt32, frames: UInt32) {
        self.byteCount = UInt32(data.count)
        self.channels = channels
        self.rawPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: data.count)
        data.copyBytes(to: self.rawPtr, count: data.count)
        self.pdPtr = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
        self.pdPtr.pointee = AudioStreamPacketDescription(
          mStartOffset: 0,
          mVariableFramesInPacket: frames,
          mDataByteSize: UInt32(data.count)
        )
      }

      deinit {
        rawPtr.deallocate()
        pdPtr.deallocate()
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
        return KagamiAudioPlayer.needMoreDataStatus
      }
      c.consumed = true
      ioNumberDataPackets.pointee = 1
      ioData.pointee.mNumberBuffers = 1
      ioData.pointee.mBuffers.mNumberChannels = c.channels
      ioData.pointee.mBuffers.mDataByteSize = c.byteCount
      ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(c.rawPtr)
      if let outDesc = outDataPacketDescription {
        outDesc.pointee = c.pdPtr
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
    guard status == noErr || status == KagamiAudioPlayer.needMoreDataStatus, outPackets > 0 else {
      return
    }
    pcmBuf.frameLength = outPackets

    if !loggedFirstNonSilent, let ch0 = pcmBuf.floatChannelData?[0] {
      var peak: Float = 0
      let n = Int(outPackets)
      for i in 0..<n {
        let v = abs(ch0[i])
        if v > peak { peak = v }
      }
      if peak > 0.001 {
        loggedFirstNonSilent = true
        KagamiDiagLog.write(
          String(format: "AudioLivePCM frames=%u peak=%.3f", outPackets, peak)
        )
        NSLog("KagamiAudioPlayer: live PCM active (frames=%u, peak=%.3f)", outPackets, peak)
      }
    }

    countLock.lock()
    queuedBuffers += 1
    countLock.unlock()

    playerNode.scheduleBuffer(pcmBuf) { [weak self] in
      guard let self else { return }
      self.countLock.lock()
      if self.queuedBuffers > 0 { self.queuedBuffers -= 1 }
      self.countLock.unlock()
    }
  }

  public func stop() {
    audioQueue.sync {
      self.stopOnQueue()
    }
  }

  private func stopOnQueue() {
    if started {
      // Note: countLock is NOT held here, so scheduleBuffer completion callbacks
      // drained synchronously by playerNode.stop() can never deadlock!
      playerNode.stop()
      engine.stop()
      engine.detach(playerNode)
      started = false
    }
    if let c = converter {
      AudioConverterDispose(c)
      converter = nil
    }
    countLock.lock()
    queuedBuffers = 0
    countLock.unlock()
  }
}
