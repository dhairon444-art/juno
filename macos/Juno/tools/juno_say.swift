import AVFoundation
import Foundation

// juno-say: macOS system voices (AVSpeechSynthesizer) for Juno's engine. No GPU, starts in a few hundred ms.
//
//   juno-say --list                 one JSON line per Premium / Enhanced English voice (and Personal Voice
//                                   when the owner has already allowed it; this tool never asks)
//   juno-say --serve                reads JSON lines {"voice": id, "text": "...", "rate": 1.0} on stdin and
//                                   answers each with frames: 4-byte little-endian length + float32 mono PCM
//                                   at 24 kHz; a zero length ends the utterance
//
// Bundled into Juno.app/Contents/Resources by build.sh; server/voice_packs.py drives it.
setvbuf(stdout, nil, _IOFBF, 1 << 16)
let outRate = 24_000.0

func usable(_ v: AVSpeechSynthesisVoice) -> Bool {
    v.language.hasPrefix("en") && (v.quality == .enhanced || v.quality == .premium || v.voiceTraits.contains(.isPersonalVoice))
}

func list() {
    let voices = AVSpeechSynthesisVoice.speechVoices().filter(usable).sorted { $0.name < $1.name }
    for v in voices {
        let quality = v.voiceTraits.contains(.isPersonalVoice) ? "personal" : (v.quality == .premium ? "premium" : "enhanced")
        let gender = v.gender == .female ? "female" : (v.gender == .male ? "male" : "")
        let row: [String: String] = ["id": v.identifier, "name": v.name, "language": v.language, "quality": quality, "gender": gender]
        if let d = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) {
            FileHandle.standardOutput.write(d); FileHandle.standardOutput.write(Data("\n".utf8))
        }
    }
}

let synth = AVSpeechSynthesizer()

func writeFrame(_ samples: [Float]) {
    var n = UInt32(samples.count * 4).littleEndian
    var data = Data(bytes: &n, count: 4)
    samples.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
    FileHandle.standardOutput.write(data)
}

func speak(voice: String, text: String, rate: Double) {
    let u = AVSpeechUtterance(string: text)
    u.voice = AVSpeechSynthesisVoice(identifier: voice) ?? AVSpeechSynthesisVoice(language: "en-US")
    // AVSpeech's default rate is 0.5 on a 0...1 scale; Juno's talk speed is 0.5x...2x.
    u.rate = Float(max(0.3, min(0.7, 0.5 * (rate <= 0 ? 1 : pow(rate, 0.6)))))
    var finished = false
    var converter: AVAudioConverter?
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outRate, channels: 1, interleaved: false)!
    synth.write(u) { buffer in
        guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else { finished = true; return }
        if converter == nil || converter!.inputFormat != pcm.format { converter = AVAudioConverter(from: pcm.format, to: target) }
        guard let conv = converter else { return }
        let cap = AVAudioFrameCount(Double(pcm.frameLength) * outRate / pcm.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
        var given = false
        _ = conv.convert(to: out, error: nil) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true; status.pointee = .haveData; return pcm
        }
        if let ch = out.floatChannelData, out.frameLength > 0 {
            writeFrame(Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength))))
            fflush(stdout)
        }
    }
    let deadline = Date().addingTimeInterval(60)
    while !finished && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    writeFrame([])
    fflush(stdout)
}

let args = CommandLine.arguments
if args.contains("--list") { list(); exit(0) }
guard args.contains("--serve") else {
    FileHandle.standardError.write(Data("usage: juno-say --list | --serve\n".utf8)); exit(2)
}
while let line = readLine() {
    guard let d = line.data(using: .utf8),
          let req = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let text = req["text"] as? String else { writeFrame([]); fflush(stdout); continue }
    speak(voice: req["voice"] as? String ?? "", text: text, rate: req["rate"] as? Double ?? 1.0)
}
