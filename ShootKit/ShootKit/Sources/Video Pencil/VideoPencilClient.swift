//
//  VideoConnectionDesktopState.swift
//  Video Pencil Camera
//
//  Created by Michael Forrest on 07/12/2022.
//

import Foundation
import Network
import VideoToolbox
import AppKit
import CoreImage

@objc public protocol VideoPencilClientDelegate: AnyObject{
    func videoPencilDidConnect(_ client: VideoPencilClient)
    func videoPencilDidDisconnect(_ client: VideoPencilClient)
    func videoPencilDidReceive(from: VideoPencilClient, frame: CIImage, presentationTimeStamp: CMTime, presentationDuration: CMTime)
}

@objc public class VideoPencilClient: NSObject, ObservableObject{
    public var logger = BaseConnectionLogger()
    
    @objc public var name: String
    @objc public var size: CGSize
    
    @Published var hasReceivedControlMessage = false
    @Published var mostRecentVideoSelection: String?
    @Published var latestCompressedSampleBuffer: CMSampleBuffer?
    @Published var encoderBitRate: Int32 = 1920 * 1000
    
    var ciContext: CIContext
    var referencePixelBuffer: CVPixelBuffer?
    var scaledReferencePixelBuffer: CVPixelBuffer?
    
    var encoder: H265Encoder?
    
    private let queue: DispatchQueue
    
    @Published var connection: NWConnection? // not visible outside ShootKit but this will trigger an objectWillChange.send() so that hasConnection will work
    
    let bonjourBrowser = ShootKit.nwBrowser(for: .videoPencilApp)
    
    /// The encoder's parameters are on their way to Video Pencil, so its frames can follow
    var parameterSetQueued = false
    /// When to ask Video Pencil for a keyframe of the drawing; on `queue`
    var drawingKeyFrameAsk = KeyFrameAsk()

    /// How far behind Video Pencil is, by the frames waiting to send and the frames it hasn't
    /// confirmed: frames are skipped while it is, so after a stall on the Wi-Fi it catches up
    /// at once instead of being sent every frame it missed (CueCam does the same). Behind
    /// `lagLock`, as frames come from the app's thread and confirmations on `queue`
    private var framesWaitingToSend = FramesWaiting()
    private var frameLag = FrameLag()
    private let lagLock = NSLock()
    private func withLag<T>(_ body: (inout FramesWaiting, inout FrameLag) -> T) -> T {
        lagLock.lock()
        defer {
            lagLock.unlock()
        }
        return body(&framesWaitingToSend, &frameLag)
    }
    private static var now: Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }

    /// A connection over the direct link failed: the next goes through the router
    var directLinkFailed = false
    /// The newest connection that got going
    weak var readyConnection: NWConnection?

    /// Connected over the direct Wi-Fi link (AWDL), not through the router
    var isOnDirectLink: Bool {
        connection?.currentPath?.availableInterfaces.contains { $0.name.hasPrefix("awdl") } == true
    }

    public var hasConnection: Bool{
        connection != nil
    }
    
    weak var delegate: VideoPencilClientDelegate?
    
    @objc public init(name: String, size: CGSize, delegate: VideoPencilClientDelegate, queue: DispatchQueue, ciContext: CIContext?=nil){
        self.name = name
        self.size = size
        self.delegate = delegate
        self.queue = queue
        self.ciContext = ciContext ?? CIContext()
        super.init()
        startBonjourDiscovery()
    }
    
    func startBonjourDiscovery(){
        bonjourBrowser.browseResultsChangedHandler = {newResults, changes in // main thread
            self.log(message: "Bonjour results changed \(newResults.debugDescription)", color: NSColor.brown)

            if let connection = self.connection{
                let myEndpointDisappeared = !newResults.contains(where: {$0.endpoint == connection.endpoint})
                if myEndpointDisappeared{
                    // endpoint that was being used has disappeared
                    self.log(message: "Video Pencil endpoint disappeared, cancelling connection", color: .red)
                    self.connection?.cancel()
                    self.stop()
                } else if !self.isOnDirectLink, let result = newResults.first(where: { $0.endpoint == connection.endpoint }), ShootKit.directLink(of: result) != nil {
                    // Through the router, and the iPad's offered over the direct link again:
                    // back onto it
                    self.log(message: "Video Pencil offered over the direct link again, moving onto it", color: .systemMint)
                    self.directLinkFailed = false
                    self.connectTo_iPad(at: result)
                }
            }else{
                if let result = newResults.first {
                    self.connectTo_iPad(at: result)
                }
            }
        }
        if let service = bonjourBrowser.browseResults.first{
            connectTo_iPad(at: service)
        }
        bonjourBrowser.start(queue: queue)
    }
    

    func start(){
        if let result = bonjourBrowser.browseResults.first{
            connectTo_iPad(at: result)
        }
    }
    
    func tryReconnecting(){
        stop()
        start()
    }

    private func connectTo_iPad(at networkBrowserResult: NWBrowser.Result){
        if connection != nil {
            log(message: "Removing existing Video Pencil connection", color: .systemOrange)
            connection?.cancel()
            decoder = nil
            encoder = nil
            capabilitiesReceivedFromPeer = nil // the next connection may be to a different version
            connection = nil
        }
        log(message: "Attempt to connect to Video Pencil at \(networkBrowserResult) port \(networkBrowserResult.metadata)", color: .systemMint)
        let parameters = ShootKit.applicationServiceParameters(peerToPeer: true)
        // The direct link when the iPad's offered over it, unless it's just failed: then
        // through the router, till the iPad's offered over it afresh
        if !directLinkFailed, let directLink = ShootKit.directLink(of: networkBrowserResult) {
            parameters.requiredInterface = directLink
            log(message: "Connecting to Video Pencil over the direct link (\(directLink.name))", color: .systemMint)
        }
        let connection = NWConnection(to: networkBrowserResult.endpoint, using: parameters)
        // Nothing waiting or owed on a new connection: frames stuck on the last one would hold
        // the count up and every frame would be skipped
        withLag { waiting, lag in
            lag = FrameLag()
            waiting.newConnection()
        }

        // Each connection's own changes: a shared handler read `self.connection`, so the old
        // connection's cancellation, coming after a new one was made, cleared the new one and its
        // ready was dropped (Video Pencil asked for video and none came)
        connection.stateUpdateHandler = { [weak self, weak connection] newState in
            guard let self, let connection else { return }
            self.handleConnectionStateChanges(newState: newState, of: connection)
        }
        
        connection.viabilityUpdateHandler = { [weak connection] isViable in
            guard let connection, connection === self.connection else { return }
            if !isViable{
                self.log(message: "Connection viability lost, attempt reconnection", color: .systemRed)
                self.tryReconnecting()
            }
        }
        // send the device name with the initial connection
        connection.send(content: name.data(using: .unicode), completion: .idempotent)
        
        connection.start(queue: queue)
        self.connection = connection
        queue.async {
            self.connection = connection // eesh
        }
        awaitNextMessage()
    }
    func handleConnectionStateChanges(newState: NWConnection.State, of connection: NWConnection){
        // One that's been replaced: only its own end matters, and that's had
        let isCurrent = connection === self.connection
        if !isCurrent, case .cancelled = newState {
            log(message: "Earlier Video Pencil connection cancelled", color: .systemOrange)
            return
        }
        guard isCurrent else { return }
        switch(newState){
        case .ready:
            readyConnection = connection
            log(message: "Video Pencil connection ready over \(connection.currentPath?.availableInterfaces.map(\.name).joined(separator: ", ") ?? "?"), awaiting message", color: .systemMint)
            if let data = try? JSONEncoder().encode(PeerCapabilities(acceptsVideoFrameHeaders: true, acceptsPlayoutDelay: true, sendsKeyFramesOnRequest: true, requestsKeyFrames: true)) {
                let message = NWProtocolFramer.Message(videoMessageType: .capabilities)
                let context = NWConnection.ContentContext(identifier: "capabilities", metadata: [message])
                connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
            }
            startReportingFrameTiming()
            DispatchQueue.main.async {
                self.delegate?.videoPencilDidConnect(self)
            }
            awaitNextMessage()
        case .failed(let error):
            log(message: "Video Pencil connection failed: " + error.localizedDescription, color: .systemRed)
            // Through the router next time, if the direct link never got going. One that worked
            // and broke (Video Pencil restarting) tries it again
            if connection.parameters.requiredInterface != nil, readyConnection !== connection {
                directLinkFailed = true
            }
            tryReconnecting()
        case .preparing:
            log(message: "Preparing connection to Video Pencil... \(connection.parameters)", color: .systemMint)
        case .waiting(let error):
            log(message: "Waiting for Video Pencil connection: \(error.localizedDescription)", color: .orange)
            // Held to a direct link it can't have: through the router instead
            if connection.parameters.requiredInterface != nil {
                directLinkFailed = true
                tryReconnecting()
            }
        case .cancelled:
            // guaranteed to be final
            log(message: "Video Pencil connection cancelled \(connection.endpoint.debugDescription)", color: .systemRed)
            stopPacing()
            stopReportingFrameTiming()
            DispatchQueue.main.async {
                // Unless a new one's been made since
                if self.connection === connection {
                    self.connection = nil
                }
                self.delegate?.videoPencilDidDisconnect(self)
            }
        default: // preparing
            log(message: "Video Pencil Connection state changed to \(newState)", color: .orange)
            break
        }
    }

    func startVideoStream(){
        parameterSetQueued = false
        // A Video Pencil that asks for keyframes when it needs one gets one a minute, not one
        // a second: over TCP no encoded frame is lost
        let keyFrameInterval = capabilitiesReceivedFromPeer?.requestsKeyFrames == true ? 60 * 30 : 30
        encoder = H265Encoder(width: 1920, height: 1080, bitRate: encoderBitRate, fps: 30, keyFrameInterval: keyFrameInterval, callbackQueue: queue)
        encoder?.delegate = self
    }
    
    func cancelVideoStream(){
        encoder = nil
    }
    
    func send<T>(basicMessage: BasicControlMessage<T>){
        guard let data = try? JSONEncoder().encode(basicMessage) else { return }
        let message = NWProtocolFramer.Message(videoMessageType: .control)
        let context = NWConnection.ContentContext(identifier: "control", metadata: [message])
        
        connection?.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed({ [weak self] error in
            if let error = error {
                self?.log(message: "Error sending control message " + error.debugDescription, color: .red)
            }
        }))
            
        awaitNextMessage()
    }
    
    func awaitNextMessage(){
        connection?.receiveMessage(completion: { content, context, isComplete, error in
//            self.log(message: "Got message \(content)")
            if let message = context?.protocolMetadata(definition: VideoProtocol.definition) as? NWProtocolFramer.Message, let frame = content{
                switch message.videoMessageType{
                case .requestVideoStream:
                    self.cancelVideoStream()
                    self.log(message: "Video stream requested by Video Pencil", color: .systemOrange)
                    self.startVideoStream()
                    
                case .cancelVideoStream:
                    self.log(message: "Video stream cancelled by Video Pencil", color: .systemOrange)
                    self.cancelVideoStream()
                    
                case .hevcParameterSet:
                    if let parameterSet = try? JSONDecoder().decode(H265ParameterSet.self, from: frame){
                        self.log(message: "HEVC parameter set received from Video Pencil (\(parameterSet.parameters), decoder exists? \(self.decoder != nil))", color: .systemOrange)
                        // received pencil layer parameterSet
                        self.createDecoderIfNeeded()
                        
                        self.decoder?.parameterSet = parameterSet.parameters
                    }else{
                        self.log(message: "Error parsing HEVC parameter set from Video Pencil \(frame)", color: .systemRed)
                    }
                
                case .videoFrame:
                    // received pencil layer
                    self.decode(frame: frame)
                case .videoFrameWithHeader:
                    self.isReceivingTimedFrames = true
                    self.createDecoderIfNeeded()
                    self.decoder?.decodeFrameWithHeader(frame)
                case .capabilities:
                    self.capabilitiesReceivedFromPeer = try? JSONDecoder().decode(PeerCapabilities.self, from: frame)

                case .playoutDelay:
                    if let setting = try? JSONDecoder().decode(PlayoutDelaySetting.self, from: frame) {
                        self.apply(playoutDelaySetting: setting)
                    }

                case .requestKeyFrame:
                    self.log(message: "Video Pencil asked for a keyframe", color: .systemOrange)
                    self.encoder?.requestKeyFrame()

                case .videoFrameConfirmed:
                    // The frame's timestamp on the iPad's clock (nanoseconds)
                    let onIPad = ((((try? JSONSerialization.jsonObject(with: frame)) as? [String: Any])?["intArguments"] as? [Int])?.first).map { Double($0) / 1_000_000_000 }
                    self.withLag { _, lag in
                        lag.confirmed(at: Self.now, onIPad: onIPad)
                    }

                case .invalid, .cameraAvailable, .handshake:
                    break
                default:
                    break // need to be careful about future messages breaking things!
                }
            }
            if let error = error {
                self.log(message: "Error receiving message \(error)", color: .red)
            }else{
                self.awaitNextMessage()
            }
        })
    }
    
    func send(controlMessage: VideoPencilControlMessage){
        let message = BasicControlMessage(command: controlMessage)
        send(basicMessage: message)
    }
    
    /// What Video Pencil has told us it can receive. Nil until its capabilities message arrives.
    var capabilitiesReceivedFromPeer: PeerCapabilities?
    var decoder: H265Decoder?

    /// Drawing frames are handed to the delegate evenly, each at its display time (a few
    /// hundredths of a second after it was drawn), rather than the moment they decode: the
    /// network delivers them in bunches, which made the drawing look jerky. Turn off to get each
    /// frame as soon as it's decoded and pace them yourself
    @objc public var pacesReceivedFrames = true
    let frameSchedule = DecodedFrameSchedule<CVPixelBuffer>()
    var pacingTimer: DispatchSourceTimer?
    static let pacingRate = 60
    func createDecoderIfNeeded(){
        if decoder == nil {
            decoder = H265Decoder(width: 1920, height: 1080, callbackQueue: queue)
            decoder?.delegate = self
            decoder?.remoteClockMap.playoutDelay = playoutDelay
        }
    }

    /// How long each drawing frame waits after its mapped draw time before it's shown, in
    /// seconds. Video Pencil's debug overlay can change it from the iPad while you watch: once
    /// it looks right, set that value here in your code
    @objc public var playoutDelay: TimeInterval = 0.070 {
        didSet { queue.async { self.decoder?.remoteClockMap.playoutDelay = self.playoutDelay } }
    }

    /// The clock map and frame counts, in the same words as CueCam's debug panel
    var frameTimingDescription: String {
        guard isReceivingTimedFrames, let decoder else {
            return "Frames: untimed (Video Pencil is not including timestamps)"
        }
        func milliseconds(_ interval: TimeInterval?) -> String {
            guard let interval else { return "–" }
            return String(format: "%+.1f ms", interval * 1000)
        }
        let clockMap = decoder.remoteClockMap.status
        let schedule = frameSchedule.status
        let estimatedClockOffset = clockMap.estimatedClockOffset.map { String(format: "%.3f s", $0) } ?? "–"
        return """
        Frames: timed (paced by timestamp)
        Clock map
          playout delay                      \(milliseconds(clockMap.playoutDelay))
          estimated clock offset             \(estimatedClockOffset)\(clockMap.isWarmingUp ? "  (warming up)" : "")
          newest frame vs estimate           \(milliseconds(clockMap.latestMeasurementAboveEstimate))
          least delayed recent vs estimate   \(milliseconds(clockMap.leastDelayedRecentMeasurementAboveEstimate))  (\(clockMap.numberOfMeasurementsHeld) of \(clockMap.clockOffsetMeasurementsToKeep) held)
          newest frame arrived               \(milliseconds(clockMap.latestTimeBetweenArrivalAndDisplay)) before its display time
          estimate may fall                  \(milliseconds(clockMap.maximumDecreasePerFrame)) per frame
          estimate may rise                  \(milliseconds(clockMap.maximumIncreasePerFrame)) per frame
          warm-up                            first \(clockMap.warmUpFrameCount) frames
        Frames
          reached the schedule               \(schedule.framesAdded)
          shown                              \(schedule.framesShown)
          skipped as late                    \(schedule.framesSkipped)
          waiting now                        \(schedule.framesWaiting)
        """
    }
    var isReceivingTimedFrames = false

    /// Sends Video Pencil our delay and frame timing twice a second while connected
    var frameTimingReportTimer: DispatchSourceTimer?
    func startReportingFrameTiming() {
        frameTimingReportTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.sendPlayoutDelay() }
        timer.resume()
        frameTimingReportTimer = timer
    }
    func stopReportingFrameTiming() {
        frameTimingReportTimer?.cancel()
        frameTimingReportTimer = nil
    }

    // on `queue`
    func apply(playoutDelaySetting setting: PlayoutDelaySetting) {
        let seconds = min(max(setting.seconds, 0), 1)
        log(message: "Video Pencil set the playout delay to \(Int(seconds * 1000)) ms", color: .systemOrange)
        playoutDelay = seconds
    }

    /// Tells Video Pencil our delay and how the frames are doing, for its debug overlay
    func sendPlayoutDelay() {
        let setting = PlayoutDelaySetting(seconds: playoutDelay, frameTimingDescription: frameTimingDescription)
        guard let connection, let data = try? JSONEncoder().encode(setting) else { return }
        let message = NWProtocolFramer.Message(videoMessageType: .playoutDelay)
        let context = NWConnection.ContentContext(identifier: "playoutDelay", metadata: [message])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }
    func decode(frame: Data){
        createDecoderIfNeeded()
        decoder?.decode(frame)
    }
    @objc enum RenderError: Int, Error{
        case formatDescriptionUnavailable
        case sampleBufferNotCreated
    }
    @objc public func sendFrame(_ image: CIImage, presentationTimeStamp: CMTime, presentationDuration: CMTime) throws{
        guard let connection = connection,
              let encoder = encoder,
              connection.state == .ready
        else { return }
        // Video Pencil's behind: skip this frame rather than add to the queue
        let skips = withLag { waiting, lag in
            waiting.isFull || lag.skips(at: Self.now)
        }
        guard !skips else { return }

        // From its own corner: rendering to a pixel buffer starts at (0, 0), so a picture placed
        // anywhere else would come out shifted or black (as CueCam found)
        let image = image.transformed(by: .init(translationX: -image.extent.minX, y: -image.extent.minY))
        var pixelBuffer: CVPixelBuffer?
        let minDimension = min(image.extent.height, image.extent.width)
        if minDimension > 1080{
            // scale it down
            let scale = 1080 / minDimension
            let scaled = image.transformed(by: .init(scaleX: scale, y: scale))
            // Kept while the scaled size stays the same (it was checked against the unscaled
            // size, so a new buffer was made every frame)
            if let current = scaledReferencePixelBuffer, CVPixelBufferGetWidth(current) == Int(scaled.extent.width), CVPixelBufferGetHeight(current) == Int(scaled.extent.height){
                
            }else{
                scaledReferencePixelBuffer = CIImage.createPixelBuffer(width: Int(scaled.extent.width), height: Int(scaled.extent.height))
            }
            if let scaledReferencePixelBuffer{
                ciContext.render(scaled, to: scaledReferencePixelBuffer)
            }
            pixelBuffer = scaledReferencePixelBuffer
            
        }else{
            if let b = image.pixelBuffer{
                pixelBuffer = b
            }else{
                if referencePixelBuffer == nil || CVPixelBufferGetWidth(referencePixelBuffer!) != Int(image.extent.width) || CVPixelBufferGetHeight(referencePixelBuffer!) != Int(image.extent.height){
                    referencePixelBuffer = CIImage.createPixelBuffer(width: Int(image.extent.width), height: Int(image.extent.height))
                }
                if let referencePixelBuffer{
                    ciContext.render(image, to: referencePixelBuffer)
                    pixelBuffer = referencePixelBuffer
                }
            }
        }
        guard let pixelBuffer  else { return }
        encoder.encode(pixelBuffer: pixelBuffer, presentationTimeStamp: presentationTimeStamp, duration: presentationDuration)
        
    }
    
    public func stop(){
        connection?.cancel()
        connection = nil
        encoder = nil
        decoder = nil
        stopPacing()
        stopReportingFrameTiming()
    }
}

extension CIImage{
    static func createPixelBuffer(width: Int, height: Int)->CVPixelBuffer?{
        guard width > 0 && height > 0 else { return nil }
        
        var copiedBuffer: CVPixelBuffer?
        
        let pixelFormat = kCVPixelFormatType_32BGRA //CVPixelBufferGetPixelFormatType(pixelBuffer)
        
        let attrs: [CFString: Any] = [
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        
        CVPixelBufferCreate(
            nil,
            width,
            height,
            pixelFormat,
            attrs as CFDictionary,
            &copiedBuffer
        )
        
        return copiedBuffer
    }
}

extension VideoPencilClient: H265EncoderDelegate{
    func videoEncoderDidExtractParameterSet(_ encoder: H265Encoder, parameterSet frames: [Data]) {
        guard let connection = connection, encoder === self.encoder else { return }
        log(message: "Sending encoder parameters to Video Pencil: \(frames.map{$0})", color: .blue)
        
        let message = NWProtocolFramer.Message(videoMessageType: .hevcParameterSet)
        let context = NWConnection.ContentContext(identifier: "parameterSet", metadata: [message])
        let parameterSet = H265ParameterSet(parameters: frames)
        let data = try! JSONEncoder().encode(parameterSet)
        
        // Frames may follow as soon as it's queued: the connection keeps them in order. Waiting
        // till it was sent dropped the first keyframe, which came straight after, so nothing
        // decoded till the next one (CueCam, 28 Nov)
        parameterSetQueued = true
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed({ [weak self] error in
            if let error = error {
                self?.log(message: "Error sending frame " + error.debugDescription, color: .red)
            }
        }))
    }
    func videoEncoderDidYieldVideoData(_ encoder: H265Encoder, compressedVideo data: Data, presentationTimeStamp: CMTime) {
        guard let connection = connection, parameterSetQueued else {
            log("VideoPencilClient Ignoring frame, no keyframe received yet", color: .orange)
            return
        }
        // Only the current encoder's: one replaced by a second stream request can still have
        // frames on their way, which would follow the new encoder's parameters and not decode
        guard encoder === self.encoder else { return }
        guard data.underestimatedCount > 0 else {
            log(message: "Skipped sending nil data", color: .yellow)
            return
        }
        let packetSize = connection.maximumDatagramSize - 40
        guard packetSize > 0 else { return }
        
        var payload = data
        var messageType = VideoMessageType.videoFrame
        // Plain frames unless the peer has said it accepts headers: older versions ignore message type 17.
        if capabilitiesReceivedFromPeer?.acceptsVideoFrameHeaders == true,
           let payloadWithHeader = try? VideoFrameHeader.payload(compressedVideoFrame: data, presentationTimeStamp: presentationTimeStamp) {
            payload = payloadWithHeader
            messageType = .videoFrameWithHeader
        }
        let message = NWProtocolFramer.Message(videoMessageType: messageType)
        let context = NWConnection.ContentContext(identifier: "videoFrame", metadata: [message])
//        log(message: "Sending everything in one go", color: .systemGreen)
        let sentOn = withLag { waiting, lag in
            lag.sent(presentationTime: presentationTimeStamp.seconds)
            return waiting.queued()
        }
        connection.send(content: payload, contentContext: context, isComplete: true, completion: .contentProcessed({ [weak self] error in
            self?.withLag { waiting, _ in
                waiting.sent(on: sentOn)
            }
            if let error = error {
                self?.log(message: "Error sending encoded video:" + error.debugDescription, color: .red)

            }
        }))
    }
    func videoEncoderDidEncodeSampleBuffer(_ encoder: H265Encoder, sampleBuffer: CMSampleBuffer) {
    }
    func videoEncoderDidFail(_ encoder: H265Encoder, error: OSStatus) {
        if error == kVTInvalidSessionErr{
            self.encoder = nil
        }
    }
}

extension VideoPencilClient: ConnectionLogger{
    public func log(_ text: String, color: NSColor) {
        logger.log(text, color: color)
    }
    public func log(message: String, color: NSColor) {
        logger.log(message: message, color: color)
    }
}

extension VideoPencilClient: H265DecoderDelegate{
    
    // on `queue`
    func videoDecoderDidDecodePixelBuffer(_ decoder: H265Decoder, pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime, presentationDuration: CMTime) {
        drawingKeyFrameAsk.decoded()
        // Timed frames (Video Pencil 2.1 and later) carry their display time on this Mac's host
        // clock: they wait for it. Untimed ones, from older versions, go straight out
        guard pacesReceivedFrames, presentationTimeStamp.isValid else {
            deliver(pixelBuffer, presentationTimeStamp: presentationTimeStamp, presentationDuration: presentationDuration)
            return
        }
        frameSchedule.add(pixelBuffer, displayTime: presentationTimeStamp, duration: presentationDuration)
        startPacingIfNeeded()
    }

    private func deliver(_ pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime, presentationDuration: CMTime) {
        delegate?.videoPencilDidReceive(from: self, frame: CIImage(cvPixelBuffer: pixelBuffer), presentationTimeStamp: presentationTimeStamp, presentationDuration: presentationDuration)
    }

    /// Ticks at 60 a second and hands on whichever frame is due, so frames go out as evenly as
    /// they were drawn (they arrive bunched by the network and the decoder)
    private func startPacingIfNeeded() {
        guard pacingTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(1_000_000_000 / Self.pacingRate)), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            self?.deliverDueFrame()
        }
        pacingTimer = timer
        timer.resume()
    }

    private func deliverDueFrame() {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let refreshInterval = CMTime(value: 1, timescale: CMTimeScale(Self.pacingRate))
        guard let due = frameSchedule.takeFrameToShow(atRefreshTime: now, refreshInterval: refreshInterval) else { return }
        deliver(due.frame, presentationTimeStamp: due.displayTime, presentationDuration: due.duration)
    }

    func stopPacing() {
        queue.async { [self] in
            pacingTimer?.cancel()
            pacingTimer = nil
            frameSchedule.removeAll()
        }
    }
    
    /// A drawing frame that wouldn't decode: the ones after it can't either, so Video Pencil's
    /// asked for a keyframe, as it only sends one a minute otherwise
    func videoDecoder(_ decoder: H265Decoder, failedWith error: OSStatus) {
        guard capabilitiesReceivedFromPeer?.sendsKeyFramesOnRequest == true, drawingKeyFrameAsk.asks(), let connection else { return }
        log(message: "Asking Video Pencil for a keyframe of the drawing", color: .systemOrange)
        let message = NWProtocolFramer.Message(videoMessageType: .requestKeyFrame)
        let context = NWConnection.ContentContext(identifier: "requestKeyFrame", metadata: [message])
        // A byte: a message without content isn't read
        connection.send(content: Data([1]), contentContext: context, isComplete: true, completion: .idempotent)
    }
}

/// Encoded frames handed to a connection and not yet sent, counted for the connection they
/// were sent on (CueCam has the same)
struct FramesWaiting {
    private(set) var connection = 0
    private(set) var count = 0
    /// More than this waiting and a frame is skipped: a few frames' slack for a bump
    static let most = 3

    var isFull: Bool {
        count > Self.most
    }

    /// A new connection starts with none waiting
    @discardableResult
    mutating func newConnection() -> Int {
        connection += 1
        count = 0
        return connection
    }

    /// The connection it went on
    mutating func queued() -> Int {
        count += 1
        return connection
    }

    mutating func sent(on connection: Int) {
        guard connection == self.connection else { return }
        count -= 1
    }
}

/// How far behind Video Pencil is, by the frames it hasn't confirmed yet (CueCam has the same).
/// Video Pencil confirms a frame once it's decoded; a send counts as done once the network has
/// it, so without this frames pile up behind a stall and the picture falls behind.
///
/// Each frame's timestamp is kept as it's sent. The iPad confirms in order, with the frame's
/// timestamp on its own clock, which moves as the Mac's does: the gap between two
/// confirmations is the gap between the frames they confirm. Frames passed over in that gap
/// were decoded without being shown (too late, a newer one behind them) and are never
/// confirmed, so they're let go then.
struct FrameLag {
    /// More unconfirmed than this and frames are skipped till it catches up: a second's worth
    static let most = 30
    /// No confirmation for this long while behind: the frames it owes are let go, so ones it
    /// never confirmed don't stop the feed for good
    static let patience: Double = 1
    /// How near a frame's timestamp must be to the one worked out from the confirmation: under
    /// half a frame at 60 frames a second
    static let tolerance: Double = 0.008
    /// No more kept than this: an older Video Pencil confirms nothing
    static let kept = 600

    /// The timestamps of frames sent and not confirmed, oldest first
    private var unconfirmed: [Double] = []
    private var lastConfirmation: Double?
    /// The last confirmed frame's timestamp, the Mac's and the iPad's
    private var lastConfirmed: (sent: Double, onIPad: Double)?

    var behind: Int {
        unconfirmed.count
    }

    mutating func sent(presentationTime: Double) {
        unconfirmed.append(presentationTime)
        if unconfirmed.count > Self.kept {
            unconfirmed.removeFirst(unconfirmed.count - Self.kept)
        }
    }

    /// `onIPad`: the frame's timestamp on the iPad's clock, nil from a Video Pencil that
    /// doesn't send it (the oldest unconfirmed frame is taken to be the one confirmed then)
    mutating func confirmed(at time: Double, onIPad: Double? = nil) {
        lastConfirmation = time
        guard !unconfirmed.isEmpty else { return }
        if let onIPad, let lastConfirmed {
            let expected = lastConfirmed.sent + (onIPad - lastConfirmed.onIPad)
            // The frames before it, not confirmed in their turn, won't be. Unless that's most of
            // them (the iPad's clock jumped): then it's taken in order
            let passedOver = unconfirmed.prefix { $0 < expected - Self.tolerance }.count
            if passedOver < unconfirmed.count, abs(unconfirmed[passedOver] - expected) <= Self.tolerance {
                unconfirmed.removeFirst(passedOver)
            }
        }
        let sent = unconfirmed.removeFirst()
        lastConfirmed = onIPad.map { (sent, $0) }
    }

    mutating func skips(at time: Double) -> Bool {
        // An older Video Pencil confirms nothing
        guard let lastConfirmation, behind > Self.most else { return false }
        if time - lastConfirmation >= Self.patience {
            unconfirmed.removeAll()
            return false
        }
        return true
    }
}
