//
//  VideoMessageType.swift
//  ShootKit
//
//  Created by Michael Forrest on 02/06/2023.
//

import Foundation
import CoreMedia

enum VideoMessageType: UInt32 {
    case invalid = 0
    case videoFrame = 2
    case hevcParameterSet = 3
    case requestVideoStream = 4
    case cancelVideoStream = 5
    case cameraAvailable = 6
    case handshake = 7
    case clock = 8
    case control = 9
//    case version = 10
    case beatSheetAvailable = 11
    case streamDeckAvailable = 12
    case videoFrameConfirmed = 16 // JSON BasicControlMessage from Video Pencil once it's decoded a frame, the frame's timestamp on its clock (nanoseconds) in intArguments
    case videoFrameWithHeader = 17 // 4-byte header length, JSON VideoFrameHeader, then the compressed frame
    case capabilities = 18 // JSON PeerCapabilities, sent by both ends after the existing handshake
    case playoutDelay = 20 // JSON PlayoutDelaySetting: how long we hold Video Pencil's drawing frames, both ways
    case requestKeyFrame = 21 // one byte, as a message without content isn't read: the receiver's decoder can't go on, so the next frame's a keyframe (to a peer that `sendsKeyFramesOnRequest`)
}

/// What this end of the connection is able to receive.
/// Every field is optional so that more can be added later without breaking older peers.
struct PeerCapabilities: Codable {
    /// True if this peer can decode `videoFrameWithHeader` messages.
    var acceptsVideoFrameHeaders: Bool?
    /// True if this peer lets Video Pencil set its playout delay (`playoutDelay`).
    var acceptsPlayoutDelay: Bool?
    /// True if this peer makes its next frame a keyframe on `requestKeyFrame`.
    var sendsKeyFramesOnRequest: Bool?
    /// True if this peer asks for a keyframe when its decoder can't go on, so the sender needn't
    /// send one every second: over TCP no encoded frame is lost, and a keyframe is many times a
    /// frame (Cuetinuity has the same)
    var requestsKeyFrames: Bool?
}

/// When to ask the other end for a keyframe (Cuetinuity has the same): at the first frame that
/// won't decode, again if they still won't after so many more (the ask or the keyframe went
/// astray), and afresh after a good frame; not at every one
struct KeyFrameAsk {
    static let askAgainAfter = 30

    private var failuresSinceAsking: Int?

    /// A frame wouldn't decode: whether to ask now
    mutating func asks() -> Bool {
        guard let failures = failuresSinceAsking, failures + 1 < Self.askAgainAfter else {
            failuresSinceAsking = 0
            return true
        }
        failuresSinceAsking = failures + 1
        return false
    }

    mutating func decoded() {
        failuresSinceAsking = nil
    }
}

/// Video Pencil tunes our playout delay from the iPad (Cuetinuity has the same). We send our
/// delay and frame timing a couple of times a second; Video Pencil sends a delay to try.
struct PlayoutDelaySetting: Codable {
    var seconds: TimeInterval
    /// From us: the clock map and frame counts, worded as CueCam's, for Video Pencil's debug overlay
    var frameTimingDescription: String?
}

struct VideoFrameHeader: Codable {
    let presentationTimeStamp: CMTime
    let decodeTimeStamp: CMTime?
    let duration: CMTime?

    /// Builds a videoFrameWithHeader message body: header length, JSON header, compressed frame.
    static func payload(compressedVideoFrame: Data, presentationTimeStamp: CMTime) throws -> Data {
        let header = VideoFrameHeader(presentationTimeStamp: presentationTimeStamp, decodeTimeStamp: nil, duration: nil)
        let headerData = try JSONEncoder().encode(header)
        var headerLength = UInt32(headerData.count).littleEndian
        var payload = Data(capacity: MemoryLayout<UInt32>.size + headerData.count + compressedVideoFrame.count)
        withUnsafeBytes(of: &headerLength) { payload.append(contentsOf: $0) }
        payload.append(headerData)
        payload.append(compressedVideoFrame)
        return payload
    }
}

struct H265ParameterSet:Codable{
    let parameters: [Data]
}
