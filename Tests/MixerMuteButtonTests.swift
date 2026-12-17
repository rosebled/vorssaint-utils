// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import CoreGraphics
import Foundation

private typealias NativeVolumeKeyEvents = PreciseVolumeKeyEvents

/// Exercise production action bodies against sinks that never write live audio.
enum MixerMuteButtonTests {
    class AlertFixture {
        var unavailable = false
        var volume: Double? = 0.37
        var mutedDisplayVolume: Double?
        var muteState = MixerVolumeMuteState()
        var writes: [Double] = []
        func setVolume(_ value: Double) { mutedDisplayVolume = nil; writes.append(value); volume = value }
    }
    struct MixerApp {
        let id: String
        var volume: Double
        var mutedRequest: Double?
    }
    class AppMuteFixture {
        var lastAudibleVolume: [String: Double] = [:]
        var writes: [Double] = []
        /// The mute branch of the mixer's `setVolume`, which
        /// `MixerUniversalRoutingTests` runs with its real body.
        func setVolume(_ value: Double, for app: MixerApp, togglingMute: Bool = false) {
            guard togglingMute, app.volume <= 0.001 else {
                if app.volume > 0.001 { lastAudibleVolume[app.id] = app.volume }
                writes.append(value)
                return
            }
            writes.append(app.mutedRequest ?? lastAudibleVolume[app.id] ?? 1)
        }
    }
    class InputFixture {
        var listenerInstalled = true
        var inputVolume: Double? = 0.62
        var effectiveInputDeviceUID: String? = "first-mic"
        var muteState = MixerVolumeMuteState()
        var writes: [Double] = []
        func setInputVolume(_ value: Double) { writes.append(value); inputVolume = value }
    }
    final class FeatureMute {
        var toggles = 0
        func toggle() { toggles += 1 }
    }
    class ControlsFixture {
        var featureAvailable = false
        let micMute = FeatureMute()
        let inputManager = Input()
    }

    enum AppVolumeMixer {
        enum Result { case applied, fallback, superseded, unconfirmed }
        final class Mixer {
            var result = Result.applied
            var requests = 0
            func requestOutputMuteToggle(completion: (Result) -> Void) {
                requests += 1
                completion(result)
            }
        }
        static let shared = Mixer()
    }
    enum PreciseVolumeKeyEvents {
        struct Event { func post(tap: CGEventTapLocation) { posts += 1 } }
        static var posts = 0
        static func muteToggle() -> [Event] { [Event(), Event()] }
    }
    enum NotchService {
        final class HUD {
            var shows = 0
            func showCurrentVolume() { shows += 1 }
        }
        static let shared = HUD()
    }

    static func run(_ suite: TestSuite) {
        AppVolumeMixer.shared.requests = 0
        PreciseVolumeKeyEvents.posts = 0
        NotchService.shared.shows = 0
        let output = Output()
        AppVolumeMixer.shared.result = .applied
        output.toggleOutputMute()
        suite.expect(AppVolumeMixer.shared.requests == 1 && NotchService.shared.shows == 1 && PreciseVolumeKeyEvents.posts == 0,
                     "output button uses queued hardware mute without a second native key when applied")
        AppVolumeMixer.shared.result = .fallback
        output.toggleOutputMute()
        suite.expect(PreciseVolumeKeyEvents.posts == 2 && NotchService.shared.shows == 1,
                     "unsupported hardware mute forwards exactly one native key pair")
        AppVolumeMixer.shared.result = .superseded
        output.toggleOutputMute()
        AppVolumeMixer.shared.result = .unconfirmed
        output.toggleOutputMute()
        suite.expect(PreciseVolumeKeyEvents.posts == 2 && NotchService.shared.shows == 1,
                     "superseded or unconfirmed output writes do not trigger another mute")
        retainedAppMute(suite)
        persistedRestoreLevels(suite)
        let alerts = Alerts()
        alerts.toggleMute()
        suite.expect(alerts.volume == 0 && alerts.displayVolume == 0.37,
                     "muted alerts really stay at zero while their slider displays the remembered position")
        alerts.toggleMute()
        suite.expect(alerts.displayVolume == 0.37 && alerts.mutedDisplayVolume == nil,
                     "unmuting clears presentation state and restores the real alert level")
        suite.expect(alerts.writes == [0, 0.37], "system-sounds button zeroes only alert volume and restores its prior level")
        alerts.unavailable = true
        alerts.toggleMute()
        suite.expect(alerts.writes.count == 2, "unavailable alert control cannot invent a volume reading")
        alerts.unavailable = false
        alerts.volume = nil
        alerts.toggleMute()
        suite.expect(alerts.writes.count == 2 && alerts.displayVolume == nil, "unread alert control performs no writes or synthetic display")
        let controls = Controls()
        controls.toggleMicrophoneMute()
        controls.toggleMicrophoneMute()
        suite.expect(controls.inputManager.writes == [0, 0.62] && controls.micMute.toggles == 0,
                     "without the mic feature the button only zeroes/restores the selected microphone volume")
        controls.featureAvailable = true
        controls.toggleMicrophoneMute()
        suite.expect(controls.inputManager.writes.count == 2 && controls.micMute.toggles == 1,
                     "with the mic feature the button delegates exclusively to its existing toggle")
        controls.inputManager.effectiveInputDeviceUID = "other-mic"
        controls.inputManager.inputVolume = 0.23
        controls.inputManager.toggleVolumeMute()
        controls.inputManager.toggleVolumeMute()
        suite.expect(controls.inputManager.writes.suffix(2) == [0, 0.23], "microphone restore levels are scoped to device UID")
        controls.inputManager.effectiveInputDeviceUID = "first-mic"
        controls.inputManager.inputVolume = 0
        controls.inputManager.toggleVolumeMute()
        suite.expect(controls.inputManager.writes.last == 0.62, "returning to the original microphone retains its own restore level")
        controls.inputManager.listenerInstalled = false
        let count = controls.inputManager.writes.count
        controls.inputManager.toggleVolumeMute()
        suite.expect(controls.inputManager.writes.count == count, "unavailable microphone cannot be changed")
        var state = MixerVolumeMuteState()
        suite.expect(state.target(volume: .nan, deviceUID: "mic") == nil
                     && state.target(volume: nil, deviceUID: "mic") == nil
                     && state.target(volume: 0.5, deviceUID: nil) == nil,
                     "invalid readings or device identities cannot generate mute writes")
        suite.expect(state.target(volume: 0, deviceUID: "already-silent") == 0.5,
                     "a device first seen silent has a usable unmute level")
        let events = NativeVolumeKeyEvents.muteToggle()
        suite.expect(events.count == 2 && events.allSatisfy(NativeVolumeKeyEvents.isPosted),
                     "output fallback creates one marked native mute press/release pair without posting it in tests")
        let decoded = events.compactMap { NSEvent(cgEvent: $0) }
        suite.expect(decoded.count == 2 && decoded.allSatisfy { ($0.data1 >> 16) & 0xffff == 7 }
                     && decoded.map { ($0.data1 >> 8) & 0xff } == [0x0a, 0x0b],
                     "native fallback uses the keyboard mute key, not a volume-zero command")
        suite.expect(events.allSatisfy { !$0.flags.contains(.maskAlternate) && !$0.flags.contains(.maskShift) },
                     "native mute fallback does not accidentally carry fine-volume modifiers")
    }

    private static func persistedRestoreLevels(_ suite: TestSuite) {
        let defaults = UserDefaults.standard
        let key = DefaultsKey.mixerMuteRestoreVolumes
        let original = defaults.object(forKey: key)
        defer {
            if let original { defaults.set(original, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        defaults.removeObject(forKey: key)
        var beforeQuit = MixerVolumeMuteState(persistencePrefix: "test:")
        suite.expect(beforeQuit.target(volume: 0.4, deviceUID: "mic") == 0, "persisted mute still writes zero")
        var relaunched = MixerVolumeMuteState(persistencePrefix: "test:")
        suite.expect(relaunched.restoreLevel(for: "mic") == 0.4 && relaunched.target(volume: 0, deviceUID: "mic") == 0.4,
                     "a control muted before a relaunch unmutes to its earlier level")
        suite.expect(MixerVolumeMuteState().restoreLevel(for: "mic") == nil,
                     "memory-only mute state never reads saved levels")
        var memoryOnly = MixerVolumeMuteState()
        _ = memoryOnly.target(volume: 0.3, deviceUID: "speaker")
        suite.expect((defaults.dictionary(forKey: key) ?? [:]).count == 1, "memory-only mute state never writes saved levels")
        MixerMuteRestoreStore.set(1.6, for: "test:boosted")
        suite.expect(MixerMuteRestoreStore.level(for: "test:boosted") == 1.6
                     && MixerVolumeMuteState(persistencePrefix: "test:").restoreLevel(for: "boosted") == 1,
                     "app boost levels are kept, while device controls clamp to full scale")
        MixerMuteRestoreStore.set(.nan, for: "test:boosted")
        MixerMuteRestoreStore.set(0, for: "test:mic")
        suite.expect(MixerMuteRestoreStore.level(for: "test:mic") == nil && defaults.object(forKey: key) == nil,
                     "invalid or silent levels clear their entry, and an empty store is removed")
    }

    private static func retainedAppMute(_ suite: TestSuite) {
        let mixer = AppMute()
        for (index, level) in [0.25, 0.5, 1.0, 1.8, 2.0].enumerated() {
            let app = MixerApp(id: "app-\(index)", volume: level)
            suite.expect(mixer.displayedVolume(for: app) == level, "unmuted app display follows actual volume")
            mixer.toggleMute(app)
            let muted = MixerApp(id: app.id, volume: 0)
            suite.expect(mixer.writes.last == 0 && mixer.displayedVolume(for: muted) == level,
                         "muting sends zero gain but retains the previous percentage/slider level, including boost")
            let writesBeforeDisplay = mixer.writes.count
            _ = mixer.displayedVolume(for: muted)
            suite.expect(mixer.writes.count == writesBeforeDisplay, "displaying a remembered value cannot unmute the audio engine")
            mixer.toggleMute(muted)
            suite.expect(mixer.writes.last == level, "unmute restores exactly the level displayed while muted")
        }
        suite.expect(mixer.displayedVolume(for: MixerApp(id: "app-0", volume: 0)) == 0.25,
                     "muted apps retain independent levels")
        suite.expect(mixer.displayedVolume(for: MixerApp(id: "app-0", volume: 0, mutedRequest: 0.9)) == 0.9,
                     "a muted level still waiting for its output is the one displayed, as unmuting resumes it")
        let unknown = MixerApp(id: "new-muted-app", volume: 0)
        suite.expect(mixer.displayedVolume(for: unknown) == 1, "unknown previous level displays the existing unity unmute default")
        mixer.toggleMute(unknown)
        suite.expect(mixer.writes.last == 1, "unknown-level display agrees with actual unmute behavior")
    }

}
