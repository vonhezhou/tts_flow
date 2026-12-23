// 由 check_pcm_startup_macos.sh 拼入 PcmOutput 的临时编译副本，使用同一原生实现。
private func hostUs() -> Int64 {
  Int64(DispatchTime.now().uptimeNanoseconds / 1000)
}

private final class FirstFrame {
  private let lock = NSLock()
  private var timestamp: Int64?

  func capture(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
    lock.lock(); defer { lock.unlock() }
    guard timestamp == nil, time.isHostTimeValid, let samples = buffer.floatChannelData else { return }
    for i in 0..<Int(buffer.frameLength) where samples[0][i] != 0 {
      precondition(samples[0][i] == 0.25 && buffer.format.sampleRate == 24000)
      let seconds = AVAudioTime.seconds(forHostTime: time.hostTime)
      timestamp = Int64((seconds + Double(i) / buffer.format.sampleRate) * 1000000)
      return
    }
  }

  func read() -> Int64? {
    lock.lock(); defer { lock.unlock() }
    return timestamp
  }
}

extension PcmOutput {
  fileprivate func monitor(_ capture: FirstFrame) {
    // 在混音前识别首帧，不用 tap 的异步交付时间代替该帧的宿主时钟。
    engine!.mainMixerNode.outputVolume = 0
    node!.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, time in
      capture.capture(buffer, time)
    }
  }
}

@main
private enum Startup {
  static func main() {
    let split = CommandLine.arguments.contains("--split")
    let config: [String: Any] = [
      "input": ["sampleRate": 24000, "channels": 1, "kind": "pcm",
                "sampleFormat": "s16le", "layout": "interleaved"],
      "buffers": ["maxWriteBytes": 65536, "inputCapacityBytes": 262144,
                  "decodedCapacityUs": 500000, "startupWatermarkUs": 60000,
                  "resumeWatermarkUs": 120000]]
    precondition(PcmOutput.validate(config) == nil)
    let capture = FirstFrame()
    var times: [String: Int64] = [:]
    let output = PcmOutput(generation: 1, config: config) { event in
      let state = event["state"] as! String
      let position = event["positionUs"] as! Int64
      if state == "failed" { fatalError("PCM output failed") }
      if state == "playing" && times["playing"] == nil { times["playing"] = hostUs() }
      if position > 0 && times["progress"] == nil {
        times["progress"] = hostUs()
        times["position"] = position
      }
      if state == "completed" {
        precondition(position == 480000)
        guard let frame = capture.read(), let start = times["write"],
              let playing = times["playing"], let progress = times["progress"],
              let threshold = times["threshold"] else { fatalError("Missing startup signal") }
        precondition(frame >= threshold && progress >= playing && playing >= threshold)
        let result: [String: Any] = [
          "prepare": CommandLine.arguments.contains("--prepare"), "split": split, "watermarkUs": threshold - start,
          "playingUs": playing - start, "firstNodeFrameUs": frame - start,
          "progressUs": progress - start, "positionUs": times["position"]!,
          "durationUs": position]
        let json = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(decoding: json, as: UTF8.self))
        exit(0)
      }
    }
    // 首包 160 ms 或每 20 ms 到达一小包。保持输入开放，避免 EOF 状态变化提前触发通知。
    let sizes = split ? [20, 20, 20, 100, 160, 160] : [160, 160, 160]
    let offsets = split ? [0, 20, 40, 60, 120, 240] : [0, 120, 240]
    let packets = sizes.map { ms in
      Array(repeating: Int16(8192), count: ms * 24).withUnsafeBytes { Data($0) }
    }
    output.open { error in
      precondition(error == nil)
      output.monitor(capture)
      let base = DispatchTime.now() + .milliseconds(400)
      for i in packets.indices {
        DispatchQueue.main.asyncAfter(deadline: base + .milliseconds(offsets[i])) {
          let now = hostUs()
          if i == 0 { times["write"] = now }
          if i == (split ? 2 : 0) { times["threshold"] = now }
          output.call("write", bytes: packets[i]) { error in
            precondition(error == nil)
            if i == packets.count - 1 {
              output.call("endInput", bytes: nil) { error in precondition(error == nil) }
            }
          }
        }
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { fatalError("PCM startup timed out") }
    dispatchMain()
  }
}
