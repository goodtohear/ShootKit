//
//  RemoteClockMap.swift
//  ShootKit
//
//  Created by Michael Forrest / LLM on 10/10/2026.
//
import CoreMedia
final class RemoteClockMap {
    /// How long after its mapped capture time each frame is shown.
    /// Must exceed keyframe transit time plus network jitter.
    var playoutDelay: TimeInterval = 0.070

    /// Enough to span several keyframe intervals, so the window always contains some quick frames.
    private let clockOffsetMeasurementsToKeep = 120
    /// The first frame is a slow keyframe, so trust the newest minimum outright until this many frames have arrived.
    private let warmUpFrameCount = 30
    /// The estimate may fall this fast when a quicker frame shows the offset was overestimated.
    private let maximumDecreasePerFrame: TimeInterval = 0.0003
    /// The estimate may rise only as fast as real clock drift (about 150 ppm at 30 fps).
    /// A standing backlog must show up as late frames, not be absorbed as a new offset.
    private let maximumIncreasePerFrame: TimeInterval = 0.000005
    /// A frame arriving this much sooner than the estimate allows means the sender's clock jumped
    private let maximumClockStep: TimeInterval = 1.0

    /// One measurement per recent frame of how far the receiver's clock is ahead of the sender's.
    /// Each is too large by however long that frame spent in transit, so the smallest is the most accurate.
    private var recentClockOffsetMeasurements: [TimeInterval] = []
    private var estimatedClockOffset: TimeInterval?
    /// Guards the state above: frames arrive on the network queue, the status is read for Video Pencil's debug overlay.
    private let stateLock = NSLock()
    private var latestClockOffsetMeasurement: TimeInterval?
    private var latestTimeBetweenArrivalAndDisplay: TimeInterval?

    /// A snapshot of the clock map's settings and current state (the same as CueCam's), for Video Pencil's debug overlay.
    struct Status {
        let playoutDelay: TimeInterval
        let clockOffsetMeasurementsToKeep: Int
        let warmUpFrameCount: Int
        let maximumDecreasePerFrame: TimeInterval
        let maximumIncreasePerFrame: TimeInterval
        let numberOfMeasurementsHeld: Int
        let isWarmingUp: Bool
        /// Receiver host clock minus sender clock, as currently estimated. Nil before the first timed frame.
        let estimatedClockOffset: TimeInterval?
        /// How far the newest frame's measurement is above the estimate: that frame's extra transit time.
        let latestMeasurementAboveEstimate: TimeInterval?
        /// The same figure for the least delayed frame still in the window.
        let leastDelayedRecentMeasurementAboveEstimate: TimeInterval?
        /// How long before its display time the newest frame arrived. Negative means it arrived late.
        let latestTimeBetweenArrivalAndDisplay: TimeInterval?
    }

    var status: Status {
        stateLock.lock(); defer { stateLock.unlock() }
        let estimate = estimatedClockOffset
        return Status(
            playoutDelay: playoutDelay,
            clockOffsetMeasurementsToKeep: clockOffsetMeasurementsToKeep,
            warmUpFrameCount: warmUpFrameCount,
            maximumDecreasePerFrame: maximumDecreasePerFrame,
            maximumIncreasePerFrame: maximumIncreasePerFrame,
            numberOfMeasurementsHeld: recentClockOffsetMeasurements.count,
            isWarmingUp: recentClockOffsetMeasurements.count < warmUpFrameCount,
            estimatedClockOffset: estimate,
            latestMeasurementAboveEstimate: estimate.flatMap { estimate in latestClockOffsetMeasurement.map { $0 - estimate } },
            leastDelayedRecentMeasurementAboveEstimate: estimate.flatMap { estimate in recentClockOffsetMeasurements.min().map { $0 - estimate } },
            latestTimeBetweenArrivalAndDisplay: latestTimeBetweenArrivalAndDisplay
        )
    }

    /// Returns the receiver host-clock time at which the frame should be displayed.
    func displayHostTime(forSenderPresentationTimeStamp senderPresentationTimeStamp: CMTime,
                         arrivalHostTime: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) -> CMTime {
        stateLock.lock(); defer { stateLock.unlock() }
        let clockOffsetMeasurement = arrivalHostTime.seconds - senderPresentationTimeStamp.seconds
        latestClockOffsetMeasurement = clockOffsetMeasurement
        // A frame can only beat the estimate by its transit time's jitter. Far more than that, and
        // the sender's clock has jumped forward (its timestamps restarted): the estimate's slow
        // fall would take a long time to absorb it, holding every frame back by the jump
        // (once 18.8 s, for over half an hour), so start measuring again
        if let estimatedClockOffset, estimatedClockOffset - clockOffsetMeasurement > maximumClockStep {
            recentClockOffsetMeasurements.removeAll()
            self.estimatedClockOffset = nil
        }
        recentClockOffsetMeasurements.append(clockOffsetMeasurement)
        if recentClockOffsetMeasurements.count > clockOffsetMeasurementsToKeep {
            recentClockOffsetMeasurements.removeFirst()
        }

        // The smallest measurement came from the frame that spent least time in transit.
        let leastDelayedClockOffsetMeasurement = recentClockOffsetMeasurements.min()!

        let isWarmingUp = recentClockOffsetMeasurements.count < warmUpFrameCount
        let previousEstimate = estimatedClockOffset ?? leastDelayedClockOffsetMeasurement
        let updatedEstimate: TimeInterval
        if isWarmingUp {
            updatedEstimate = leastDelayedClockOffsetMeasurement
        } else {
            let desiredChange = leastDelayedClockOffsetMeasurement - previousEstimate
            let limitedChange = max(-maximumDecreasePerFrame,
                                           min(maximumIncreasePerFrame, desiredChange))
            updatedEstimate = previousEstimate + limitedChange
        }
        estimatedClockOffset = updatedEstimate

        let displayTime = senderPresentationTimeStamp.seconds + updatedEstimate + playoutDelay
        latestTimeBetweenArrivalAndDisplay = displayTime - arrivalHostTime.seconds
        return CMTime(seconds: displayTime, preferredTimescale: 1_000_000_000)
    }
}
