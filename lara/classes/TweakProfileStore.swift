//
//  TweakProfileStore.swift
//  lara
//
//  Centralized persistent profile for selected tweaks, enabling:
//  - Two-phase respring-aware restore after reboot/panic
//    (Phase 1: Files/Fonts/System -> Respring -> Phase 2: Live/RemoteCall)
//  - Panic Guard (records in-flight tweak to skip if a kernel panic hits)
//  - Pause Live Tweaks (temporarily revert live effects while keeping profile)
//  - Original System Backup Manager (never overwrites existing clean backups)
//  - JSON Profile Export / Import
//  - One-tap Reset All to Default
//

import Foundation
import Combine
import SwiftUI
import UIKit
import Darwin
import notify

// MARK: - Data Model

struct TweakProfile: Codable, Equatable {
    // SpringBoard / RemoteCall Effects (RemoteView)
    var snowEnabled: Bool = false
    var animeClockEnabled: Bool = false
    var gravityShakeEnabled: Bool = false
    var statusBarColorsEnabled: Bool = false
    var islandGlowEnabled: Bool = false
    var islandGlowColorHex: String = "#AF52DE"
    var statusClockFormatEnabled: Bool = false
    var hideIconLabelsEnabled: Bool = false
    var homeGridEnabled: Bool = false
    var homeGridColumns: Int = 4
    var homeGridRows: Int = 6
    var dockColumnsEnabled: Bool = false
    var dockColumns: Int = 5
    var upsideDownEnabled: Bool = false

    // Standalone SpringBoard Tweaks
    var iconShapesEnabled: Bool = false
    var floatingDockEnabled: Bool = false
    var dragCoefficientEnabled: Bool = false

    // Cyanide Home SpringBoard Patches
    var disableAppLibrary: Bool = false
    var disableIconFlyIn: Bool = false
    var hideNewAppDots: Bool = false
    var zeroWakeAnimation: Bool = false
    var zeroBacklightFade: Bool = false
    var doubleTapToLock: Bool = false
    var appSwitcherGridEnabled: Bool = false
    var homeLayoutExtrasEnabled: Bool = false
    var sbCustomizerExtrasEnabled: Bool = false
    var switcherAutoCloseEnabled: Bool = false

    // Cyanide Status RemoteCall / Daemon
    var dynamicStageEnabled: Bool = false
    var lockedPreviewsEnabled: Bool = false
    var fastLockXAlwaysOn: Bool = false
    var silentAutomationsEnabled: Bool = false

    // VFS / SSV Overwrites (lost on reboot / panic)
    var hideHomeBarEnabled: Bool = false
    var appliedFonts: [String: String] = [:]          // targetPath -> localSourcePath
    var systemColorOverrides: [String: [UInt8]] = [:] // entryName -> [r, g, b, a]

    // Persistent /var System Tweaks (tracked for active count & Reset All)
    var liquidGlassKeys: [String: Bool] = [:]
    var showHiddenIconsEnabled: Bool = false
    var lockScreenDurationEnabled: Bool = false
    var callRecordingSilenced: Bool = false
    var watchPairingOverrideEnabled: Bool = false
}

enum ReapplyPhase: String, Identifiable {
    case preRespring
    case live

    var id: String { rawValue }
}

enum TweakTier: String, CaseIterable, Identifiable {
    case vfs = "VFS / System Files"
    case system = "Persistent System"
    case springBoard = "SpringBoard / RemoteCall"

    var id: String { rawValue }

    var phase: ReapplyPhase {
        switch self {
        case .vfs, .system: return .preRespring
        case .springBoard: return .live
        }
    }

    var icon: String {
        switch self {
        case .springBoard: return "sparkles"
        case .vfs: return "cpu"
        case .system: return "externaldrive.fill"
        }
    }

    var lifetimeHint: String {
        switch self {
        case .springBoard: return "Apply AFTER respring. Cleared on respring or reboot."
        case .vfs: return "Apply FIRST, then respring. Cleared on reboot or panic."
        case .system: return "Apply FIRST, then respring. Survives reboot; reverted by Reset All."
        }
    }
}

struct SavedTweakItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let tier: TweakTier
    let forget: () -> Void
}

struct TweakBatchResult: Identifiable {
    enum Status: String {
        case applied
        case restored
        case skipped
        case failed
    }

    let id = UUID()
    let name: String
    let status: Status
    let detail: String
}

struct TweakBatchSummary {
    let appliedCount: Int
    let restoredCount: Int
    let skippedCount: Int
    let failedCount: Int
    let needsRespring: Bool
    let needsReboot: Bool
    let completedPhase: ReapplyPhase?
    let hasPendingLivePhase: Bool
    let results: [TweakBatchResult]
}

// MARK: - Backup Manager Types

enum BackupKind: String, CaseIterable, Identifiable {
    case mobileGestalt
    case globalPrefs
    case preferenceStore
    case featureFlags
    case homeBar
    case fonts
    case systemColors
    case passcode
    case passcodeStyle
    case callRecording
    case supervision

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mobileGestalt: return "MobileGestalt"
        case .globalPrefs: return "GlobalPreferences (Liquid Glass)"
        case .preferenceStore: return "System / Animation / Camera Prefs"
        case .featureFlags: return "Feature Flags"
        case .homeBar: return "Home Bar (Assets.car)"
        case .fonts: return "Original System Fonts"
        case .systemColors: return "SystemColors (DarkStandard.car)"
        case .passcode: return "Passcode Theme Icons"
        case .passcodeStyle: return "Passcode Style Digits"
        case .callRecording: return "Call Recording Sounds"
        case .supervision: return "Supervision Profile"
        }
    }

    var requiredCapability: String {
        switch self {
        case .mobileGestalt, .passcode, .passcodeStyle, .callRecording, .supervision:
            return "Needs SBX"
        case .homeBar, .fonts, .systemColors, .globalPrefs, .preferenceStore, .featureFlags:
            return "Needs VFS or SBX"
        }
    }
}

struct BackupEntry: Identifiable {
    let id: BackupKind
    let title: String
    let exists: Bool
    let fileCount: Int
    let byteSize: Int64
    let modifiedAt: Date?
    let canRestoreNow: Bool
    let requiredCapability: String
}

// MARK: - Export / Import Bundle

struct TweakProfileBundle: Codable {
    var version: Int = 1
    var exportedAt: Date = Date()
    var profile: TweakProfile
    var stringParams: [String: String] = [:]
    var doubleParams: [String: Double] = [:]
    var intParams: [String: Int] = [:]
    var boolParams: [String: Bool] = [:]
    var dirtyZeroEnabledNames: [String] = []
}

// MARK: - Store & Batch Engine

final class TweakProfileStore: ObservableObject {
    static let shared = TweakProfileStore()

    @Published private(set) var profile: TweakProfile
    @Published var isRunning: Bool = false
    @Published var currentStep: String = ""
    @Published var completedSteps: Int = 0
    @Published var totalSteps: Int = 0
    @Published var lastResults: [TweakBatchResult] = []
    @Published var lastRunWasReset: Bool = false
    @Published var lastRunWasPause: Bool = false
    @Published var interruptedTweakKey: String?
    @Published var interruptedTweakName: String?
    @Published private(set) var lastPhase1BootTime: Int64

    private let batchQueue = DispatchQueue(label: "com.lumid.larp.profile.batch", qos: .userInitiated)
    private let fm = FileManager.default
    private let defaults = UserDefaults.standard

    private static let lastPhase1BootKey = "larp.profile.lastPhase1BootTime"
    private static let inFlightKeyStorage = "larp.profile.inFlightKey"
    private static let inFlightNameStorage = "larp.profile.inFlightName"

    static let systemColorPath = "/System/Library/PrivateFrameworks/CoreUI.framework/DesignLibrary-iOS.bundle/iOSRepositories/DarkStandard.car"
    static let homeBarAssetsPath = "/System/Library/PrivateFrameworks/MaterialKit.framework/Assets.car"
    static let lockDurationPrefsPath = "/var/mobile/Library/Preferences/com.apple.springboard.plist"
    static let nanoRegistryPlistPath = "/var/mobile/Library/Preferences/com.apple.NanoRegistry.plist"
    static let supervisionPlistPath = "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles/Library/ConfigurationProfiles/CloudConfigurationDetails.plist"
    static let callRecordingTargetDir = "/var/mobile/Library/CallServices/Greetings/default"

    static let allLiquidGlassKeys: [String] = [
        "SolariumForceFallback",
        "com.apple.SwiftUI.DisableSolarium",
        "SBDisableSpecularEverywhereUsingLSSAssertion",
        "SBDisableSpecularEverywhere",
        "SolariumDisableOuterRefraction",
        "SolariumAllowHDR",
        "SBExcludeAllClearGlassShadows",
        "SBExcludeSearchShadow",
        "com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck",
        "com.apple.SwiftUI.IgnoreSolariumOptOut",
        "com.apple.SwiftUI.IgnoreSolariumHardwareCheck",
        "UISolariumForceFallback",
        "SBDisallowGlassTime",
        "SBDisableGlassDock",
        "SBDisallowGlassButtons",
        "SBDisallowGlassLockScreen"
    ]

    private static let nuggetPlistKeys: [(String, String)] = [
        ("SBSuppressDynamicIslandCompletely", fileloc.springboard.rawValue),
        ("SBShowAuthenticationEngineeringUI", fileloc.springboard.rawValue),
        ("UIStatusBarShowBuildVersion", fileloc.globalprefs.rawValue),
        ("NSForceRightToLeftWritingDirection", fileloc.globalprefs.rawValue),
        ("NSForceLeftToRightWritingDirection", fileloc.globalprefs.rawValue),
        ("GesturesEnabled", fileloc.globalprefs.rawValue),
        ("SBDisableClockIconSecondsHand", fileloc.globalprefs.rawValue),
        ("SBHardwareButtonHintDropletsAlwaysVisibleInSnapshots", fileloc.globalprefs.rawValue),
        ("BKHideAppleLogoOnLaunch", fileloc.backboardd.rawValue),
        ("SBNeverBreadcrumb", fileloc.springboard.rawValue),
        ("SBShowSupervisionTextOnLockScreen", fileloc.springboard.rawValue),
        ("OverrideTimeLimitEveryoneMode", fileloc.airdrop.rawValue),
        ("SBDontLockAfterCrash", fileloc.springboard.rawValue),
        ("SBDontDimOrLockOnAC", fileloc.springboard.rawValue),
        ("SBHideLowPowerAlerts", fileloc.springboard.rawValue),
        ("SBHideACPower", fileloc.springboard.rawValue),
        ("SBAlwaysShowSystemApertureInSnapshots", fileloc.springboard.rawValue),
        ("SBExtendedDisplayOverrideSupportForAirPlayAndDontFileRadars", fileloc.springboard.rawValue),
        ("SBIconVisibility", fileloc.globalprefs.rawValue),
        ("SBSearchDisabledDomains", fileloc.globalprefs.rawValue),
        ("EnableWakeGestureHaptic", fileloc.coremotion.rawValue),
        ("PlaySoundOnPaste", fileloc.pasteboard.rawValue),
        ("AnnounceAllPastes", fileloc.pasteboard.rawValue),
        ("MetalForceHudEnabled", fileloc.globalprefs.rawValue),
        ("iMessageDiagnosticsEnabled", fileloc.globalprefs.rawValue),
        ("IDSDiagnosticsEnabled", fileloc.globalprefs.rawValue),
        ("VCDiagnosticsEnabled", fileloc.globalprefs.rawValue),
        ("AccessoryDeveloperEnabled", fileloc.globalprefs.rawValue),
        ("debugGestureEnabled", fileloc.appstore.rawValue),
        ("DebugModeEnabled", fileloc.notes.rawValue),
        ("BKDigitizerVisualizeTouches", fileloc.backboardd.rawValue)
    ]

    private static let knownFontTargets: [String] = [
        laramgr.fontpath,
        laramgr.italicfontpath,
        laramgr.monofontpath,
        "/System/Library/Fonts/Core/ADTNumeric.ttc"
    ]

    private static let exportStringKeys = [
        "statusBarTimeFormat", "statusTintWiFi", "statusTintCellular", "statusTintNetwork",
        "statusTintBattery", "statusTintClock", "animeClockTintHex", "ch_sbc_dock_bundle", "ch_autoclose_bundles",
        "ch_lock_duration_seconds", "cy.powercuff.level", "SnowBoardLiteSelectedThemeID"
    ]
    private static let exportDoubleKeys = [
        "homeSnowDensity", "homeSnowSize", "homeSnowSpeed", "animeClockScale", "animeClockOffset",
        "nativeIslandGlowRadius", "nativeIslandGlowOpacity", "ch_drag_coefficient",
        "ch_layout_left", "ch_layout_right", "ch_layout_top", "ch_layout_bottom",
        "ch_layout_dock_left", "ch_layout_dock_right", "ch_layout_home_scale", "ch_layout_dock_scale",
        "cy.flx.interval"
    ]
    private static let exportIntKeys = [
        "iconShapeSelection", "ch_sbc_dock", "ch_sbc_cols", "ch_sbc_rows",
        "ch_sbc_first_page", "ch_sbc_other_page", "cy.nano.max", "cy.nano.min",
        "cy.nano.minChip", "cy.nano.minQuick", "cy.stage.slots"
    ]
    private static let exportBoolKeys = [
        "homeSnowFillScreen", "animeClockAnimated", "animeClockSeconds", "animeClockTintEnabled",
        "nativeIslandGlowKeepVisible", "larpFloatingDockRecent", "larpFloatingDockLibrary",
        "ch_sbc_hide_labels", "ch_sbc_arrange", "ch_sbc_auto_dock", "SnowBoardLiteEnabled",
        "LiveWPEnabled", "cy.flx.pulse", "cy.flx.unlock", "cy.flx.blockMusic",
        "cy.flx.blockFlash", "cy.flx.blockLPM", "cy.flx.diag", "lara.ota.disabled"
    ]

    private var docsURL: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private var profileURL: URL {
        docsURL.appendingPathComponent("LarpTweakProfile.json")
    }

    static var systemColorBackupURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SystemColor", isDirectory: true)
            .appendingPathComponent("DarkStandard.car.orig")
    }

    private var homeBarBackupURL: URL {
        docsURL.appendingPathComponent("CH_MaterialKit_Assets.car.backup")
    }

    private var globalPrefsBackupURL: URL {
        docsURL.appendingPathComponent("SavedGlobalPrefs.plist")
    }

    private var gestaltBackupURL: URL {
        docsURL.appendingPathComponent("SavedGestalt.plist")
    }

    private var mgExtrasOriginalURL: URL {
        docsURL.appendingPathComponent("MobileGestalt", isDirectory: true)
            .appendingPathComponent("Original.plist")
    }

    private var prefStoreBackupDir: URL {
        docsURL.appendingPathComponent("LaraPreferenceBackups", isDirectory: true)
    }

    private var featureFlagBackupDir: URL {
        prefStoreBackupDir.appendingPathComponent("FeatureFlags", isDirectory: true)
    }

    private var fontsBackupDir: URL {
        docsURL.appendingPathComponent("Fonts", isDirectory: true)
            .appendingPathComponent("Originals", isDirectory: true)
    }

    private var supervisionBackupURL: URL {
        docsURL.appendingPathComponent("SupervisionBackup.plist")
    }

    private var callRecordingBackupDir: URL {
        docsURL.appendingPathComponent("CallRecordingSoundBackups", isDirectory: true)
    }

    private var passcodeBackupDir: URL {
        docsURL.appendingPathComponent("PasscodeBackups", isDirectory: true)
    }

    private var passcodeStyleBackupDir: URL {
        docsURL.appendingPathComponent("PasscodeStyleBackups", isDirectory: true)
    }

    private init() {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LarpTweakProfile.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(TweakProfile.self, from: data) {
            self.profile = decoded
        } else {
            self.profile = TweakProfile()
        }
        let d = UserDefaults.standard
        let storedBoot = d.object(forKey: Self.lastPhase1BootKey) as? NSNumber
        self.lastPhase1BootTime = storedBoot?.int64Value ?? 0
        self.interruptedTweakKey = d.string(forKey: Self.inFlightKeyStorage)
        self.interruptedTweakName = d.string(forKey: Self.inFlightNameStorage)
    }

    // MARK: - Boot Time & Two-Phase Helpers

    static func currentBootTime() -> Int64 {
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        var boottime = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctl(&mib, 2, &boottime, &size, nil, 0) == 0 else { return 0 }
        return Int64(boottime.tv_sec)
    }

    var phase1Items: [SavedTweakItem] {
        activeSavedItems.filter { $0.tier.phase == .preRespring }
    }

    var phase2Items: [SavedTweakItem] {
        activeSavedItems.filter { $0.tier.phase == .live }
    }

    var phase1AppliedThisBoot: Bool {
        let boot = Self.currentBootTime()
        return boot > 0 && lastPhase1BootTime == boot
    }

    var needsTwoPhaseFlow: Bool {
        !phase1Items.isEmpty && !phase2Items.isEmpty
    }

    var nextRecommendedPhase: ReapplyPhase? {
        if !phase1Items.isEmpty && !phase1AppliedThisBoot {
            return .preRespring
        }
        if !phase2Items.isEmpty {
            return .live
        }
        if !phase1Items.isEmpty {
            return .preRespring
        }
        return nil
    }

    private func setPhase1AppliedThisBoot(_ applied: Bool) {
        let value = applied ? Self.currentBootTime() : 0
        let apply = {
            self.lastPhase1BootTime = value
            self.defaults.set(NSNumber(value: value), forKey: Self.lastPhase1BootKey)
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private static func phase1Signature(_ p: TweakProfile) -> [String] {
        [
            "\(p.hideHomeBarEnabled)",
            p.appliedFonts.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: ";"),
            p.systemColorOverrides.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: ";"),
            p.liquidGlassKeys.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: ";"),
            "\(p.showHiddenIconsEnabled)",
            "\(p.lockScreenDurationEnabled)",
            "\(p.callRecordingSilenced)",
            "\(p.watchPairingOverrideEnabled)"
        ]
    }

    // MARK: - Panic Guard

    private func markInFlight(key: String, name: String) {
        defaults.set(key, forKey: Self.inFlightKeyStorage)
        defaults.set(name, forKey: Self.inFlightNameStorage)
        defaults.synchronize()
    }

    private func clearInFlight() {
        defaults.removeObject(forKey: Self.inFlightKeyStorage)
        defaults.removeObject(forKey: Self.inFlightNameStorage)
        defaults.synchronize()
        let clearUI = {
            self.interruptedTweakKey = nil
            self.interruptedTweakName = nil
        }
        if Thread.isMainThread {
            clearUI()
        } else {
            DispatchQueue.main.async(execute: clearUI)
        }
    }

    func dismissInterruptedWarning() {
        clearInFlight()
    }

    func disableInterruptedTweak() {
        if let key = interruptedTweakKey,
           let item = activeSavedItems.first(where: { $0.id == key }) {
            item.forget()
        }
        clearInFlight()
    }

    // MARK: - Persistence

    func update(_ mutate: @escaping (inout TweakProfile) -> Void) {
        let apply = {
            let previous = self.profile
            var copy = previous
            mutate(&copy)
            if copy != previous {
                let phase1Changed = Self.phase1Signature(previous) != Self.phase1Signature(copy)
                self.profile = copy
                self.saveLocked(copy)
                if phase1Changed {
                    self.setPhase1AppliedThisBoot(false)
                }
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    func notifyExternalDefaultsChanged(phase1Changed: Bool = false) {
        let notify = {
            if phase1Changed {
                self.setPhase1AppliedThisBoot(false)
            }
            self.objectWillChange.send()
        }
        if Thread.isMainThread {
            notify()
        } else {
            DispatchQueue.main.async(execute: notify)
        }
    }

    private func saveLocked(_ value: TweakProfile) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: profileURL, options: .atomic)
    }

    // MARK: - Derived External States

    private func enabledDirtyZeroTweaks() -> [ZeroTweak] {
        guard let raw = defaults.string(forKey: "tweakArrayV2"),
              let sections = [ZeroSection](rawValue: raw) else {
            return []
        }
        return sections.flatMap { $0.tweaks }.filter { $0.isOn }
    }

    private var snowBoardLiteActive: Bool {
        defaults.bool(forKey: "SnowBoardLiteEnabled") && cy_sbl_has_selected()
    }

    private var liveWPActive: Bool {
        let path = defaults.string(forKey: "LiveWPVideoPath") ?? ""
        return defaults.bool(forKey: "LiveWPEnabled") && !path.isEmpty && fm.fileExists(atPath: path)
    }

    private var powercuffLevel: String {
        let level = defaults.string(forKey: "cy.powercuff.level") ?? "off"
        return level.isEmpty ? "off" : level
    }

    private var hasSystemColorBackup: Bool {
        fm.fileExists(atPath: Self.systemColorBackupURL.path)
    }

    private var hasFontBackups: Bool {
        let files = (try? fm.contentsOfDirectory(atPath: fontsBackupDir.path)) ?? []
        return !files.isEmpty
    }

    private var hasPasscodeBackups: Bool {
        let files = (try? fm.contentsOfDirectory(atPath: passcodeBackupDir.path)) ?? []
        return !files.isEmpty
    }

    private var hasPasscodeStyleBackups: Bool {
        let files = (try? fm.contentsOfDirectory(atPath: passcodeStyleBackupDir.path)) ?? []
        return files.contains { $0.hasSuffix(".orig") }
    }

    private var hasCallRecordingBackups: Bool {
        let files = (try? fm.contentsOfDirectory(atPath: callRecordingBackupDir.path)) ?? []
        return files.contains { $0.hasSuffix(".orig") }
    }

    // MARK: - Active Saved Tweaks Listing

    var activeSavedItems: [SavedTweakItem] {
        var items: [SavedTweakItem] = []
        let p = profile

        // Phase 1: VFS / System Files
        let dz = enabledDirtyZeroTweaks()
        if !dz.isEmpty {
            items.append(SavedTweakItem(id: "dirtyZero", title: "dirtyZero Tweaks", subtitle: "\(dz.count) enabled", tier: .vfs) { [weak self] in
                self?.resetDirtyZeroSelection()
                self?.notifyExternalDefaultsChanged(phase1Changed: true)
            })
        }
        if p.hideHomeBarEnabled {
            items.append(SavedTweakItem(id: "hideHomeBar", title: "Hide Home Bar", subtitle: "MaterialKit Assets.car", tier: .vfs) { [weak self] in self?.update { $0.hideHomeBarEnabled = false } })
        }
        if !p.appliedFonts.isEmpty {
            items.append(SavedTweakItem(id: "fonts", title: "Custom Fonts", subtitle: "\(p.appliedFonts.count) target(s)", tier: .vfs) { [weak self] in self?.update { $0.appliedFonts = [:] } })
        }
        if !p.systemColorOverrides.isEmpty {
            items.append(SavedTweakItem(id: "systemColors", title: "SystemColor Overrides", subtitle: "\(p.systemColorOverrides.count) color(s)", tier: .vfs) { [weak self] in self?.update { $0.systemColorOverrides = [:] } })
        }

        // Phase 1: Persistent System
        if !p.liquidGlassKeys.isEmpty {
            items.append(SavedTweakItem(id: "liquidGlass", title: "Liquid Glass", subtitle: "\(p.liquidGlassKeys.count) key(s)", tier: .system) { [weak self] in self?.update { $0.liquidGlassKeys = [:] } })
        }
        if p.showHiddenIconsEnabled {
            items.append(SavedTweakItem(id: "showHiddenIcons", title: "Show Hidden Icons", subtitle: "SBIconVisibility", tier: .system) { [weak self] in self?.update { $0.showHiddenIconsEnabled = false } })
        }
        if p.lockScreenDurationEnabled {
            let secs = defaults.string(forKey: "ch_lock_duration_seconds") ?? "30"
            items.append(SavedTweakItem(id: "lockScreenDuration", title: "Lock Screen Duration", subtitle: "\(secs)s", tier: .system) { [weak self] in self?.update { $0.lockScreenDurationEnabled = false } })
        }
        if defaults.bool(forKey: "lara.ota.disabled") {
            items.append(SavedTweakItem(id: "otaDisabled", title: "OTA Updates Blocked", subtitle: "launchd disabled.plist", tier: .system) { [weak self] in
                self?.defaults.set(false, forKey: "lara.ota.disabled")
                self?.notifyExternalDefaultsChanged(phase1Changed: true)
            })
        }
        if defaults.bool(forKey: "lara.screentime.disabled") {
            items.append(SavedTweakItem(id: "screenTimeDisabled", title: "Screen Time Disabled", subtitle: "launchd disabled.plist", tier: .system) { [weak self] in
                self?.defaults.set(false, forKey: "lara.screentime.disabled")
                self?.notifyExternalDefaultsChanged(phase1Changed: true)
            })
        }
        if p.callRecordingSilenced {
            items.append(SavedTweakItem(id: "callRecording", title: "Call Recording Sound", subtitle: "Disclosure sounds silenced", tier: .system) { [weak self] in self?.update { $0.callRecordingSilenced = false } })
        }
        if p.watchPairingOverrideEnabled {
            items.append(SavedTweakItem(id: "watchPairing", title: "Watch Pairing Override", subtitle: "NanoRegistry range", tier: .system) { [weak self] in self?.update { $0.watchPairingOverrideEnabled = false } })
        }

        // Phase 2: SpringBoard / RemoteCall
        if p.snowEnabled {
            items.append(SavedTweakItem(
                id: "snow", title: "Home Screen Snow",
                subtitle: "Density \(Int(defaultsDouble("homeSnowDensity", fallback: 20))), size \(Int(defaultsDouble("homeSnowSize", fallback: 4))) pt",
                tier: .springBoard
            ) { [weak self] in self?.update { $0.snowEnabled = false } })
        }
        if p.animeClockEnabled {
            items.append(SavedTweakItem(
                id: "animeClock", title: "Anime Clock",
                subtitle: "Scale \(Int((defaultsDouble("animeClockScale", fallback: 1.0) * 100).rounded()))%",
                tier: .springBoard
            ) { [weak self] in self?.update { $0.animeClockEnabled = false } })
        }
        if p.gravityShakeEnabled {
            items.append(SavedTweakItem(
                id: "gravity", title: "Gravity Shake Toggle",
                subtitle: "Shake to drop/restore icons",
                tier: .springBoard
            ) { [weak self] in self?.update { $0.gravityShakeEnabled = false } })
        }
        if p.statusBarColorsEnabled {
            items.append(SavedTweakItem(
                id: "statusBarColors", title: "Status Bar Colors",
                subtitle: "Custom Wi-Fi, signal, network, battery, clock and Focus tints",
                tier: .springBoard
            ) { [weak self] in self?.update { $0.statusBarColorsEnabled = false } })
        }
        if p.islandGlowEnabled {
            items.append(SavedTweakItem(
                id: "islandGlow", title: "Dynamic Island Glow",
                subtitle: "\(p.islandGlowColorHex), radius \(Int(defaultsDouble("nativeIslandGlowRadius", fallback: 18))) pt",
                tier: .springBoard
            ) { [weak self] in self?.update { $0.islandGlowEnabled = false } })
        }
        if p.statusClockFormatEnabled {
            let fmt = defaults.string(forKey: "statusBarTimeFormat") ?? "HH:mm"
            items.append(SavedTweakItem(
                id: "statusClockFormat", title: "Status Bar Time Format",
                subtitle: fmt,
                tier: .springBoard
            ) { [weak self] in self?.update { $0.statusClockFormatEnabled = false } })
        }
        if p.hideIconLabelsEnabled {
            items.append(SavedTweakItem(
                id: "hideIconLabels", title: "Hide Icon Labels",
                subtitle: "RemoteCall SpringBoard patch",
                tier: .springBoard
            ) { [weak self] in self?.update { $0.hideIconLabelsEnabled = false } })
        }
        if p.homeGridEnabled {
            items.append(SavedTweakItem(
                id: "homeGrid", title: "Home Screen Grid",
                subtitle: "\(p.homeGridColumns)×\(p.homeGridRows)",
                tier: .springBoard
            ) { [weak self] in self?.update { $0.homeGridEnabled = false } })
        }
        if p.dockColumnsEnabled {
            items.append(SavedTweakItem(
                id: "dockColumns", title: "Dock Columns",
                subtitle: "\(p.dockColumns) icons",
                tier: .springBoard
            ) { [weak self] in self?.update { $0.dockColumnsEnabled = false } })
        }
        if p.upsideDownEnabled {
            items.append(SavedTweakItem(
                id: "upsideDown", title: "Upside Down Rotation",
                subtitle: "SpringBoard orientation patch",
                tier: .springBoard
            ) { [weak self] in self?.update { $0.upsideDownEnabled = false } })
        }
        if p.iconShapesEnabled {
            let names = ["Circle", "Heart", "Triple Drop", "Finansiki"]
            let idx = max(0, min(3, defaults.integer(forKey: "iconShapeSelection")))
            items.append(SavedTweakItem(
                id: "iconShapes", title: "Icon Shapes",
                subtitle: names[idx],
                tier: .springBoard
            ) { [weak self] in self?.update { $0.iconShapesEnabled = false } })
        }
        if p.floatingDockEnabled {
            items.append(SavedTweakItem(
                id: "floatingDock", title: "iPad Floating Dock",
                subtitle: "SpringBoard floating dock",
                tier: .springBoard
            ) { [weak self] in self?.update { $0.floatingDockEnabled = false } })
        }
        if p.dragCoefficientEnabled {
            let coeff = defaultsDouble("ch_drag_coefficient", fallback: 1.0)
            items.append(SavedTweakItem(
                id: "dragCoefficient", title: "Drag Coefficient",
                subtitle: "\(Int((coeff * 100).rounded()))%",
                tier: .springBoard
            ) { [weak self] in self?.update { $0.dragCoefficientEnabled = false } })
        }
        if p.disableAppLibrary {
            items.append(SavedTweakItem(id: "disableAppLibrary", title: "Disable App Library", subtitle: "SpringBoard patch", tier: .springBoard) { [weak self] in self?.update { $0.disableAppLibrary = false } })
        }
        if p.disableIconFlyIn {
            items.append(SavedTweakItem(id: "disableIconFlyIn", title: "Disable Icon Fly-In", subtitle: "SpringBoard patch", tier: .springBoard) { [weak self] in self?.update { $0.disableIconFlyIn = false } })
        }
        if p.hideNewAppDots {
            items.append(SavedTweakItem(id: "hideNewAppDots", title: "Hide New App Dots", subtitle: "SpringBoard patch", tier: .springBoard) { [weak self] in self?.update { $0.hideNewAppDots = false } })
        }
        if p.zeroWakeAnimation {
            items.append(SavedTweakItem(id: "zeroWakeAnimation", title: "Zero Wake Animation", subtitle: "SpringBoard patch", tier: .springBoard) { [weak self] in self?.update { $0.zeroWakeAnimation = false } })
        }
        if p.zeroBacklightFade {
            items.append(SavedTweakItem(id: "zeroBacklightFade", title: "Zero Backlight Fade", subtitle: "SpringBoard patch", tier: .springBoard) { [weak self] in self?.update { $0.zeroBacklightFade = false } })
        }
        if p.doubleTapToLock {
            items.append(SavedTweakItem(id: "doubleTapToLock", title: "Double-Tap to Lock", subtitle: "SpringBoard gesture recognizers", tier: .springBoard) { [weak self] in self?.update { $0.doubleTapToLock = false } })
        }
        if p.appSwitcherGridEnabled {
            items.append(SavedTweakItem(id: "appSwitcherGrid", title: "App Switcher Grid", subtitle: "Grid switcher style", tier: .springBoard) { [weak self] in self?.update { $0.appSwitcherGridEnabled = false } })
        }
        if p.homeLayoutExtrasEnabled {
            items.append(SavedTweakItem(id: "homeLayoutExtras", title: "Home Layout Extras", subtitle: "Custom padding & icon scaling", tier: .springBoard) { [weak self] in self?.update { $0.homeLayoutExtrasEnabled = false } })
        }
        if p.sbCustomizerExtrasEnabled {
            items.append(SavedTweakItem(id: "sbCustomizerExtras", title: "SBCustomizer Extras", subtitle: "Page capacities & dock/label tweaks", tier: .springBoard) { [weak self] in self?.update { $0.sbCustomizerExtrasEnabled = false } })
        }
        if p.switcherAutoCloseEnabled {
            items.append(SavedTweakItem(id: "switcherAutoClose", title: "Switcher Auto-Close", subtitle: "Auto-remove quit app cards", tier: .springBoard) { [weak self] in self?.update { $0.switcherAutoCloseEnabled = false } })
        }
        if snowBoardLiteActive {
            items.append(SavedTweakItem(id: "snowBoardLite", title: "SnowBoard Lite Theme", subtitle: selectedSnowBoardThemeName(), tier: .springBoard) { [weak self] in
                self?.defaults.set(false, forKey: "SnowBoardLiteEnabled")
                self?.notifyExternalDefaultsChanged()
            })
        }
        if liveWPActive {
            let path = defaults.string(forKey: "LiveWPVideoPath") ?? ""
            items.append(SavedTweakItem(id: "liveWP", title: "LiveWP Wallpaper", subtitle: URL(fileURLWithPath: path).lastPathComponent, tier: .springBoard) { [weak self] in
                self?.defaults.set(false, forKey: "LiveWPEnabled")
                self?.notifyExternalDefaultsChanged()
            })
        }
        if p.dynamicStageEnabled {
            let slots = max(1, min(4, defaults.integer(forKey: "cy.stage.slots") == 0 ? 4 : defaults.integer(forKey: "cy.stage.slots")))
            items.append(SavedTweakItem(id: "dynamicStage", title: "Dynamic Stage Lite", subtitle: "\(slots) slot(s)", tier: .springBoard) { [weak self] in self?.update { $0.dynamicStageEnabled = false } })
        }
        if p.lockedPreviewsEnabled {
            items.append(SavedTweakItem(id: "lockedPreviews", title: "Locked App Previews", subtitle: "BulletinBoard override", tier: .springBoard) { [weak self] in self?.update { $0.lockedPreviewsEnabled = false } })
        }
        if p.fastLockXAlwaysOn {
            items.append(SavedTweakItem(id: "fastLockX", title: "FastLockX Always-On", subtitle: "Face ID retry timer", tier: .springBoard) { [weak self] in self?.update { $0.fastLockXAlwaysOn = false } })
        }
        if p.silentAutomationsEnabled {
            items.append(SavedTweakItem(id: "silentAutomations", title: "Silent Automations", subtitle: "Hide Shortcuts banners", tier: .springBoard) { [weak self] in self?.update { $0.silentAutomationsEnabled = false } })
        }
        if powercuffLevel != "off" {
            items.append(SavedTweakItem(id: "powercuff", title: "Powercuff", subtitle: "Level: \(powercuffLevel)", tier: .springBoard) { [weak self] in
                self?.defaults.set("off", forKey: "cy.powercuff.level")
                self?.notifyExternalDefaultsChanged()
            })
        }

        return items
    }

    var activeCount: Int {
        activeSavedItems.count
    }

    var hasAnyBackupOrTrackedChange: Bool {
        if activeCount > 0 { return true }
        if fm.fileExists(atPath: homeBarBackupURL.path) { return true }
        if fm.fileExists(atPath: globalPrefsBackupURL.path) { return true }
        if fm.fileExists(atPath: gestaltBackupURL.path) { return true }
        if fm.fileExists(atPath: mgExtrasOriginalURL.path) { return true }
        if fm.fileExists(atPath: supervisionBackupURL.path) { return true }
        if hasSystemColorBackup || hasFontBackups || hasPasscodeBackups || hasPasscodeStyleBackups || hasCallRecordingBackups { return true }
        if PreferenceStore.shared.hasBackup(domains: Set(PrefDomain.allCases)) { return true }
        if PreferenceStore.shared.hasAnyFeatureFlagBackup { return true }
        return false
    }

    // MARK: - Phase-Split Re-apply

    func reapplyAll(mgr: laramgr, completion: @escaping (TweakBatchSummary) -> Void) {
        let phase = nextRecommendedPhase ?? .live
        reapply(phase: phase, mgr: mgr, completion: completion)
    }

    func reapply(phase: ReapplyPhase, mgr: laramgr, completion: @escaping (TweakBatchSummary) -> Void) {
        guard !isRunning else { return }
        let snapshot = profile
        let dzTweaks = enabledDirtyZeroTweaks()
        let otaDisabled = defaults.bool(forKey: "lara.ota.disabled")
        let sblActive = snowBoardLiteActive
        let liveWP = liveWPActive
        let pcLevel = powercuffLevel
        let hasLivePhase = !phase2Items.isEmpty
        let generation = mgr.lifecycleGeneration
        let canUseRC = mgr.rcready && !mgr.appInBackground && !mgr.lifecycleTeardownInFlight
            && !mgr.backgroundSuspendInFlight && mgr.sbProc != nil && !(mgr.sbProc?.isBroken ?? true)

        CyanideHomeRuntime.bootstrap()
        cySyncVarRW(mgr)

        var stepCount = 0
        if phase == .preRespring {
            if !dzTweaks.isEmpty { stepCount += 1 }
            if snapshot.hideHomeBarEnabled { stepCount += 1 }
            stepCount += snapshot.appliedFonts.count
            if !snapshot.systemColorOverrides.isEmpty { stepCount += 1 }
            if !snapshot.liquidGlassKeys.isEmpty { stepCount += 1 }
            if snapshot.showHiddenIconsEnabled { stepCount += 1 }
            if snapshot.lockScreenDurationEnabled { stepCount += 1 }
            if otaDisabled { stepCount += 1 }
            if snapshot.callRecordingSilenced { stepCount += 1 }
            if snapshot.watchPairingOverrideEnabled { stepCount += 1 }
        } else {
            let rcFlags: [Bool] = [
                snapshot.snowEnabled, snapshot.animeClockEnabled, snapshot.gravityShakeEnabled,
                snapshot.statusBarColorsEnabled, snapshot.islandGlowEnabled, snapshot.statusClockFormatEnabled,
                snapshot.hideIconLabelsEnabled, snapshot.homeGridEnabled, snapshot.dockColumnsEnabled,
                snapshot.upsideDownEnabled, snapshot.iconShapesEnabled, snapshot.floatingDockEnabled,
                snapshot.dragCoefficientEnabled, snapshot.disableAppLibrary, snapshot.disableIconFlyIn,
                snapshot.hideNewAppDots, snapshot.zeroWakeAnimation, snapshot.zeroBacklightFade,
                snapshot.doubleTapToLock, snapshot.appSwitcherGridEnabled, snapshot.homeLayoutExtrasEnabled,
                snapshot.sbCustomizerExtrasEnabled, snapshot.switcherAutoCloseEnabled,
                sblActive, liveWP, snapshot.dynamicStageEnabled, snapshot.lockedPreviewsEnabled,
                snapshot.fastLockXAlwaysOn, snapshot.silentAutomationsEnabled
            ]
            stepCount += rcFlags.filter { $0 }.count
            if pcLevel != "off" { stepCount += 1 }
        }

        isRunning = true
        lastRunWasReset = false
        lastRunWasPause = false
        completedSteps = 0
        totalSteps = max(stepCount, 1)
        currentStep = phase == .preRespring ? L("Phase 1: Preparing files…") : L("Phase 2: Applying live tweaks…")
        lastResults = []

        batchQueue.async { [weak self] in
            guard let self else { return }
            var results: [TweakBatchResult] = []
            var needsRespring = false
            var needsReboot = false
            var done = 0

            func report(_ name: String, _ status: TweakBatchResult.Status, _ detail: String) {
                done += 1
                results.append(TweakBatchResult(name: name, status: status, detail: detail))
                DispatchQueue.main.async {
                    self.currentStep = name
                    self.completedSteps = done
                }
            }

            func guarded(_ key: String, _ name: String, _ body: () -> (TweakBatchResult.Status, String)) {
                self.markInFlight(key: key, name: name)
                let (status, detail) = body()
                report(name, status, detail)
            }

            if phase == .preRespring {
                // ---- Phase 1, Tier A: VFS / SSV Overwrites ----
                if !dzTweaks.isEmpty {
                    if mgr.vfsready {
                        guarded("dirtyZero", "dirtyZero") {
                            var pathsZeroed = 0
                            for tweak in dzTweaks {
                                for path in tweak.paths {
                                    if mgr.vfszeropage(at: path, dumb: true) { pathsZeroed += 1 }
                                }
                            }
                            if pathsZeroed > 0 { needsRespring = true }
                            return (pathsZeroed > 0 ? .applied : .failed, "\(pathsZeroed) file(s) zeroed")
                        }
                    } else {
                        report("dirtyZero", .skipped, "Needs VFS")
                    }
                }

                if snapshot.hideHomeBarEnabled {
                    if mgr.vfsready {
                        guarded("hideHomeBar", "Hide Home Bar") {
                            if !self.fm.fileExists(atPath: self.homeBarBackupURL.path),
                               let data = mgr.vfsread(path: Self.homeBarAssetsPath, maxSize: 32 * 1024 * 1024),
                               !data.isEmpty {
                                try? data.write(to: self.homeBarBackupURL, options: .atomic)
                            }
                            let ok = mgr.vfszeropage(at: Self.homeBarAssetsPath, dumb: true)
                            if ok { needsRespring = true }
                            return (ok ? .applied : .failed, ok ? "Assets.car zeroed" : "VFS zero failed")
                        }
                    } else {
                        report("Hide Home Bar", .skipped, "Needs VFS")
                    }
                }

                if !snapshot.appliedFonts.isEmpty {
                    var anyApplied = false
                    for (target, sourcePath) in snapshot.appliedFonts.sorted(by: { $0.key < $1.key }) {
                        let targetName = (target as NSString).lastPathComponent
                        guard mgr.vfsready || mgr.sbxready else {
                            report("Font: \(targetName)", .skipped, "Needs VFS or SBX")
                            continue
                        }
                        guard self.fm.fileExists(atPath: sourcePath) else {
                            report("Font: \(targetName)", .failed, "Saved source font missing")
                            continue
                        }
                        guarded("fonts", "Font: \(targetName)") {
                            let res = FontOverwriteSafety.backupAndOverwrite(
                                mgr: mgr, target: target, sourceURL: URL(fileURLWithPath: sourcePath)
                            )
                            if res.ok { anyApplied = true }
                            return (res.ok ? .applied : .failed, res.message)
                        }
                    }
                    if anyApplied {
                        lara_flush_font_caches()
                        needsRespring = true
                    }
                }

                if !snapshot.systemColorOverrides.isEmpty {
                    if mgr.vfsready || mgr.sbxready {
                        guarded("systemColors", "SystemColors") {
                            let res = self.reapplySystemColors(mgr: mgr, overrides: snapshot.systemColorOverrides)
                            if res.ok { needsRespring = true }
                            return (res.ok ? .applied : .failed, res.message)
                        }
                    } else {
                        report("SystemColors", .skipped, "Needs VFS or SBX")
                    }
                }

                // ---- Phase 1, Tier B: Persistent /var Tweaks ----
                if !snapshot.liquidGlassKeys.isEmpty {
                    if mgr.sbxready || mgr.vfsready {
                        guarded("liquidGlass", "Liquid Glass") {
                            let res = self.reapplyLiquidGlass(mgr: mgr, keys: snapshot.liquidGlassKeys)
                            if res.ok { needsRespring = true }
                            return (res.ok ? .applied : .failed, res.message)
                        }
                    } else {
                        report("Liquid Glass", .skipped, "Needs VFS or SBX")
                    }
                }

                if snapshot.showHiddenIconsEnabled {
                    if mgr.sbxready || mgr.vfsready {
                        guarded("showHiddenIcons", "Show Hidden Icons") {
                            let res = mgr.setplistvalue(path: fileloc.globalprefs.rawValue, key: ("SBIconVisibility", true), force: true)
                            if res.ok { needsRespring = true }
                            return (res.ok ? .applied : .failed, res.message)
                        }
                    } else {
                        report("Show Hidden Icons", .skipped, "Needs VFS or SBX")
                    }
                }

                if snapshot.lockScreenDurationEnabled {
                    if mgr.sbxready || mgr.vfsready {
                        guarded("lockScreenDuration", "Lock Screen Duration") {
                            let raw = self.defaults.string(forKey: "ch_lock_duration_seconds") ?? "30"
                            let secs = max(1, Int64(raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 30)
                            let res = mgr.setplistvalue(path: Self.lockDurationPrefsPath, key: ("SBMinimumLockscreenIdleTime", NSNumber(value: secs)), force: true)
                            if res.ok {
                                lara_flush_cfprefsd()
                                needsRespring = true
                            }
                            return (res.ok ? .applied : .failed, res.ok ? "\(secs)s" : res.message)
                        }
                    } else {
                        report("Lock Screen Duration", .skipped, "Needs VFS or SBX")
                    }
                }

                if otaDisabled {
                    if mgr.vfsready {
                        guarded("otaDisabled", "OTA Updates Blocked") {
                            let ok = ota_set_disabled(true)
                            if ok { needsReboot = true }
                            return (ok ? .applied : .failed, ok ? "Reboot required" : "ota_set_disabled failed")
                        }
                    } else {
                        report("OTA Updates Blocked", .skipped, "Needs VFS")
                    }
                }

                if snapshot.callRecordingSilenced {
                    if mgr.sbxready {
                        guarded("callRecording", "Call Recording Sound") {
                            let ok = self.applyCallRecordingSilence(mgr: mgr)
                            if ok { needsRespring = true }
                            return (ok ? .applied : .failed, ok ? "Silenced" : "Failed to silence")
                        }
                    } else {
                        report("Call Recording Sound", .skipped, "Needs SBX")
                    }
                }

                if snapshot.watchPairingOverrideEnabled {
                    if mgr.sbxready {
                        guarded("watchPairing", "Watch Pairing Override") {
                            let ok = self.applyWatchPairingOverride(mgr: mgr)
                            if ok { needsRespring = true }
                            return (ok ? .applied : .failed, ok ? "Written" : "Failed to write")
                        }
                    } else {
                        report("Watch Pairing Override", .skipped, "Needs SBX")
                    }
                }

                let appliedCount = results.filter { $0.status == .applied }.count
                if appliedCount > 0 {
                    self.setPhase1AppliedThisBoot(true)
                }
            } else {
                // ---- Phase 2, Tier C: Live SpringBoard / RemoteCall Tweaks ----
                let rcFlags: [(Bool, String, String)] = [
                    (snapshot.snowEnabled, "snow", "Home Screen Snow"),
                    (snapshot.animeClockEnabled, "animeClock", "Anime Clock"),
                    (snapshot.gravityShakeEnabled, "gravity", "Gravity Shake Toggle"),
                    (snapshot.statusBarColorsEnabled, "statusBarColors", "Status Bar Colors"),
                    (snapshot.islandGlowEnabled, "islandGlow", "Dynamic Island Glow"),
                    (snapshot.statusClockFormatEnabled, "statusClockFormat", "Status Bar Time Format"),
                    (snapshot.hideIconLabelsEnabled, "hideIconLabels", "Hide Icon Labels"),
                    (snapshot.homeGridEnabled, "homeGrid", "Home Screen Grid"),
                    (snapshot.dockColumnsEnabled, "dockColumns", "Dock Columns"),
                    (snapshot.upsideDownEnabled, "upsideDown", "Upside Down Rotation"),
                    (snapshot.iconShapesEnabled, "iconShapes", "Icon Shapes"),
                    (snapshot.floatingDockEnabled, "floatingDock", "iPad Floating Dock"),
                    (snapshot.dragCoefficientEnabled, "dragCoefficient", "Drag Coefficient"),
                    (snapshot.disableAppLibrary, "disableAppLibrary", "Disable App Library"),
                    (snapshot.disableIconFlyIn, "disableIconFlyIn", "Disable Icon Fly-In"),
                    (snapshot.hideNewAppDots, "hideNewAppDots", "Hide New App Dots"),
                    (snapshot.zeroWakeAnimation, "zeroWakeAnimation", "Zero Wake Animation"),
                    (snapshot.zeroBacklightFade, "zeroBacklightFade", "Zero Backlight Fade"),
                    (snapshot.doubleTapToLock, "doubleTapToLock", "Double-Tap to Lock"),
                    (snapshot.appSwitcherGridEnabled, "appSwitcherGrid", "App Switcher Grid"),
                    (snapshot.homeLayoutExtrasEnabled, "homeLayoutExtras", "Home Layout Extras"),
                    (snapshot.sbCustomizerExtrasEnabled, "sbCustomizerExtras", "SBCustomizer Extras"),
                    (snapshot.switcherAutoCloseEnabled, "switcherAutoClose", "Switcher Auto-Close"),
                    (sblActive, "snowBoardLite", "SnowBoard Lite Theme"),
                    (liveWP, "liveWP", "LiveWP Wallpaper"),
                    (snapshot.dynamicStageEnabled, "dynamicStage", "Dynamic Stage Lite"),
                    (snapshot.lockedPreviewsEnabled, "lockedPreviews", "Locked App Previews"),
                    (snapshot.fastLockXAlwaysOn, "fastLockX", "FastLockX Always-On"),
                    (snapshot.silentAutomationsEnabled, "silentAutomations", "Silent Automations")
                ]

                if rcFlags.contains(where: { $0.0 }) {
                    if canUseRC, let proc = mgr.sbProc, mgr.lifecycleGeneration == generation, ch_remote_begin_operation() {
                        defer { ch_remote_end_operation() }
                        ch_remote_set_session(proc)
                        let cyProc = Unmanaged.passUnretained(proc).toOpaque()

                        if snapshot.snowEnabled {
                            guarded("snow", "Home Screen Snow") {
                                let d = self.defaultsDouble("homeSnowDensity", fallback: 20)
                                let s = self.defaultsDouble("homeSnowSize", fallback: 4)
                                let sp = self.defaultsDouble("homeSnowSpeed", fallback: 55)
                                let fill = self.defaults.object(forKey: "homeSnowFillScreen") as? Bool ?? true
                                let msg = lara_home_snow(proc, true, d, s, sp, fill) ?? "No result"
                                return (!self.isRemoteCallFailure(msg) ? .applied : .failed, msg)
                            }
                        }
                        if snapshot.animeClockEnabled {
                            guarded("animeClock", "Anime Clock") {
                                let anim = self.defaults.object(forKey: "animeClockAnimated") as? Bool ?? true
                                let secs = self.defaults.bool(forKey: "animeClockSeconds")
                                let scale = self.defaultsDouble("animeClockScale", fallback: 1.0)
                                let tintOn = self.defaults.bool(forKey: "animeClockTintEnabled")
                                let tintHex = tintOn ? (self.defaults.string(forKey: "animeClockTintHex") ?? "#FF9500") : nil
                                let offset = self.defaultsDouble("animeClockOffset", fallback: 0.0)
                                let msg = lara_flexclock(proc, true, anim, 92.0 * scale, offset, tintHex, secs) ?? "No result"
                                return (!self.isRemoteCallFailure(msg) ? .applied : .failed, msg)
                            }
                        }
                        if snapshot.gravityShakeEnabled {
                            guarded("gravity", "Gravity Shake Toggle") {
                                let msg = lara_gravity_toggle(proc) ?? "No result"
                                return (!self.isRemoteCallFailure(msg) ? .applied : .failed, msg)
                            }
                        }
                        if snapshot.statusBarColorsEnabled {
                            guarded("statusBarColors", "Status Bar Colors") {
                                let palette: [String: String] = [
                                    "wifi": self.defaults.string(forKey: "statusTintWiFi") ?? "#39D5FF",
                                    "cellular": self.defaults.string(forKey: "statusTintCellular") ?? "#A783FF",
                                    "network": self.defaults.string(forKey: "statusTintNetwork") ?? "#FFB755",
                                    "battery": self.defaults.string(forKey: "statusTintBattery") ?? "#4BDF88",
                                    "clock": self.defaults.string(forKey: "statusTintClock") ?? "#FFFFFF"
                                ]
                                let json = (try? JSONSerialization.data(withJSONObject: palette)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                                let msg = status_bar_apply_colors(proc, true, json) ?? "No result"
                                return (!self.isRemoteCallFailure(msg) ? .applied : .failed, msg)
                            }
                        }
                        if snapshot.islandGlowEnabled {
                            guarded("islandGlow", "Dynamic Island Glow") {
                                let (r, g, b) = Self.hexToRGB(snapshot.islandGlowColorHex)
                                let radius = self.defaultsDouble("nativeIslandGlowRadius", fallback: 18.0)
                                let opacity = self.defaultsDouble("nativeIslandGlowOpacity", fallback: 0.8)
                                let keep = self.defaults.object(forKey: "nativeIslandGlowKeepVisible") as? Bool ?? true
                                let msg = dynamic_island_apply_native(proc, true, r, g, b, radius, opacity, keep) ?? "No result"
                                return (!self.isRemoteCallFailure(msg) ? .applied : .failed, msg)
                            }
                        }
                        if snapshot.statusClockFormatEnabled {
                            guarded("statusClockFormat", "Status Bar Time Format") {
                                let fmt = self.defaults.string(forKey: "statusBarTimeFormat") ?? "HH:mm"
                                let msg = lara_status_clock(proc, true, fmt) ?? "No result"
                                return (!self.isRemoteCallFailure(msg) ? .applied : .failed, msg)
                            }
                        }
                        if snapshot.hideIconLabelsEnabled {
                            guarded("hideIconLabels", "Hide Icon Labels") {
                                let hidden = hide_icon_labels(proc)
                                return (.applied, "hide_icon_labels -> \(hidden)")
                            }
                        }
                        if snapshot.homeGridEnabled {
                            guarded("homeGrid", "Home Screen Grid") {
                                let ok = patch_homescreen_grid(proc, Int32(snapshot.homeGridColumns), Int32(snapshot.homeGridRows))
                                return (ok ? .applied : .failed, "\(snapshot.homeGridColumns)×\(snapshot.homeGridRows)")
                            }
                        }
                        if snapshot.dockColumnsEnabled {
                            guarded("dockColumns", "Dock Columns") {
                                let rc = set_dock_icon_count(proc, Int32(snapshot.dockColumns))
                                return (rc == 0 ? .applied : .failed, "columns=\(snapshot.dockColumns) rc=\(rc)")
                            }
                        }
                        if snapshot.upsideDownEnabled {
                            guarded("upsideDown", "Upside Down Rotation") {
                                let rc = enable_upside_down(proc)
                                return (rc == 0 ? .applied : .failed, "rc=\(rc)")
                            }
                        }
                        if snapshot.iconShapesEnabled {
                            guarded("iconShapes", "Icon Shapes") {
                                let shape = Int32(max(0, min(3, self.defaults.integer(forKey: "iconShapeSelection"))))
                                let msg = lara_icon_shapes(proc, true, shape) ?? "No result"
                                return (msg.contains("mask applied") ? .applied : .failed, msg)
                            }
                        }
                        if snapshot.floatingDockEnabled {
                            guarded("floatingDock", "iPad Floating Dock") {
                                let ok = ch_floatingdock_apply()
                                if ok {
                                    let recent = self.defaults.object(forKey: "larpFloatingDockRecent") as? Bool ?? true
                                    let lib = self.defaults.object(forKey: "larpFloatingDockLibrary") as? Bool ?? true
                                    _ = ch_floatingdock_set_options(recent, lib)
                                }
                                return (ok ? .applied : .failed, ok ? "Enabled" : "Failed")
                            }
                        }
                        if snapshot.dragCoefficientEnabled {
                            guarded("dragCoefficient", "Drag Coefficient") {
                                let raw = self.defaultsDouble("ch_drag_coefficient", fallback: 1.0)
                                let clamped = raw.isFinite ? min(2.0, max(0.01, raw)) : 1.0
                                let ok = ch_drag_coefficient_apply(clamped)
                                return (ok ? .applied : .failed, String(format: "%.2f", clamped))
                            }
                        }
                        if snapshot.disableAppLibrary {
                            guarded("disableAppLibrary", "Disable App Library") {
                                let ok = ch_disable_app_library()
                                return (ok ? .applied : .failed, ok ? "Applied" : "Failed")
                            }
                        }
                        if snapshot.disableIconFlyIn {
                            guarded("disableIconFlyIn", "Disable Icon Fly-In") {
                                let ok = ch_disable_icon_fly_in()
                                return (ok ? .applied : .failed, ok ? "Applied" : "Failed")
                            }
                        }
                        if snapshot.hideNewAppDots {
                            guarded("hideNewAppDots", "Hide New App Dots") {
                                let ok = ch_hide_new_app_dots()
                                return (ok ? .applied : .failed, ok ? "Applied" : "Failed")
                            }
                        }
                        if snapshot.zeroWakeAnimation {
                            guarded("zeroWakeAnimation", "Zero Wake Animation") {
                                let ok = ch_zero_wake_animation()
                                return (ok ? .applied : .failed, ok ? "Applied" : "Failed")
                            }
                        }
                        if snapshot.zeroBacklightFade {
                            guarded("zeroBacklightFade", "Zero Backlight Fade") {
                                let ok = ch_zero_backlight_fade()
                                return (ok ? .applied : .failed, ok ? "Applied" : "Failed")
                            }
                        }
                        if snapshot.doubleTapToLock {
                            guarded("doubleTapToLock", "Double-Tap to Lock") {
                                let ok = ch_double_tap_to_lock()
                                return (ok ? .applied : .failed, ok ? "Applied" : "Failed")
                            }
                        }
                        if snapshot.appSwitcherGridEnabled {
                            guarded("appSwitcherGrid", "App Switcher Grid") {
                                let ok = ch_appswitchergrid_apply()
                                return (ok ? .applied : .failed, ok ? "Applied" : "Failed")
                            }
                        }
                        if snapshot.homeLayoutExtrasEnabled {
                            guarded("homeLayoutExtras", "Home Layout Extras") {
                                ch_layout_prepare_device_info()
                                let l = self.defaultsDouble("ch_layout_left", fallback: 0)
                                let r = self.defaultsDouble("ch_layout_right", fallback: 0)
                                let t = self.defaultsDouble("ch_layout_top", fallback: 0)
                                let b = self.defaultsDouble("ch_layout_bottom", fallback: 0)
                                let dl = self.defaultsDouble("ch_layout_dock_left", fallback: 0)
                                let dr = self.defaultsDouble("ch_layout_dock_right", fallback: 0)
                                let hs = self.defaultsDouble("ch_layout_home_scale", fallback: 100) / 100.0
                                let ds = self.defaultsDouble("ch_layout_dock_scale", fallback: 100) / 100.0
                                let ok = ch_layout_apply_in_session(l, r, t, b, dl, dr, hs, ds)
                                return (ok ? .applied : .failed, ok ? "Applied" : "Failed")
                            }
                        }
                        if snapshot.sbCustomizerExtrasEnabled {
                            guarded("sbCustomizerExtras", "SBCustomizer Extras") {
                                let dock = Int32(self.defaultsInt("ch_sbc_dock", fallback: 4))
                                let cols = Int32(self.defaultsInt("ch_sbc_cols", fallback: 4))
                                let rows = Int32(self.defaultsInt("ch_sbc_rows", fallback: 6))
                                let hide = self.defaults.bool(forKey: "ch_sbc_hide_labels")
                                let arrange = self.defaults.bool(forKey: "ch_sbc_arrange")
                                let firstPage = Int32(self.defaultsInt("ch_sbc_first_page", fallback: 24))
                                let otherPage = Int32(self.defaultsInt("ch_sbc_other_page", fallback: 24))
                                let autoDock = self.defaults.bool(forKey: "ch_sbc_auto_dock")
                                let bundle = (self.defaults.string(forKey: "ch_sbc_dock_bundle") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                let ok = ch_sbcustomizer_apply(dock, cols, rows, hide, arrange, firstPage, otherPage, autoDock, bundle.isEmpty ? nil : (bundle as NSString).utf8String)
                                if hide {
                                    _ = ch_sbcustomizer_swizzle_home_labels_hidden()
                                    _ = ch_sbcustomizer_hide_home_labels()
                                }
                                return (ok ? .applied : .failed, ok ? "Applied" : "Failed")
                            }
                        }
                        if snapshot.switcherAutoCloseEnabled {
                            guarded("switcherAutoClose", "Switcher Auto-Close") {
                                let list = self.defaults.string(forKey: "ch_autoclose_bundles") ?? ""
                                if list.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    return (.skipped, "No bundle IDs configured")
                                }
                                let ok = ch_autoclose_apply(list)
                                return (ok ? .applied : .failed, ok ? "Observers installed" : "Failed")
                            }
                        }
                        if sblActive {
                            guarded("snowBoardLite", "SnowBoard Lite Theme") {
                                let ok = cy_sbl_apply(cyProc)
                                return (ok ? .applied : .failed, ok ? "Applied" : "Failed")
                            }
                        }
                        if liveWP {
                            guarded("liveWP", "LiveWP Wallpaper") {
                                let ok = cy_livewp_apply(cyProc)
                                return (ok ? .applied : .failed, ok ? "Applied" : "Failed")
                            }
                        }
                        if snapshot.dynamicStageEnabled {
                            guarded("dynamicStage", "Dynamic Stage Lite") {
                                let slots = Int32(max(1, min(4, self.defaultsInt("cy.stage.slots", fallback: 4))))
                                let ok = cy_stagestrip_apply(cyProc, slots)
                                if ok { cy_stagestrip_start_loop() }
                                return (ok ? .applied : .failed, ok ? "Installed" : "Failed")
                            }
                        }
                        if snapshot.lockedPreviewsEnabled {
                            guarded("lockedPreviews", "Locked App Previews") {
                                let ok = cy_lockedpreviews_apply(cyProc)
                                return (ok ? .applied : .failed, ok ? "Applied" : "Failed")
                            }
                        }
                        if snapshot.fastLockXAlwaysOn {
                            guarded("fastLockX", "FastLockX Always-On") {
                                let pulse = self.defaults.object(forKey: "cy.flx.pulse") as? Bool ?? true
                                let unlock = self.defaults.bool(forKey: "cy.flx.unlock")
                                let blockMusic = self.defaults.object(forKey: "cy.flx.blockMusic") as? Bool ?? true
                                let blockFlash = self.defaults.object(forKey: "cy.flx.blockFlash") as? Bool ?? true
                                let blockLPM = self.defaults.bool(forKey: "cy.flx.blockLPM")
                                let diag = self.defaults.bool(forKey: "cy.flx.diag")
                                let interval = self.defaultsDouble("cy.flx.interval", fallback: 1.0)
                                let ok = cy_fastlockx_always_on(cyProc, true, pulse, unlock, blockMusic, blockFlash, blockLPM, diag, interval)
                                return (ok ? .applied : .failed, ok ? "Enabled" : "Failed")
                            }
                        }
                        if snapshot.silentAutomationsEnabled {
                            guarded("silentAutomations", "Silent Automations") {
                                let rc = cy_silentautomations_set(cyProc, true)
                                return (rc >= 0 ? .applied : .failed, "result=\(rc)")
                            }
                        }
                    } else {
                        for (enabled, _, name) in rcFlags where enabled {
                            report(name, .skipped, "Needs RC")
                        }
                    }
                }

                if pcLevel != "off" {
                    if mgr.dsready {
                        guarded("powercuff", "Powercuff") {
                            let ok = pcLevel.withCString { cy_powercuff_apply($0) }
                            return (ok ? .applied : .failed, "level=\(pcLevel)")
                        }
                    } else {
                        report("Powercuff", .skipped, "Needs Exploit")
                    }
                }
            }

            self.clearInFlight()

            let summary = TweakBatchSummary(
                appliedCount: results.filter { $0.status == .applied }.count,
                restoredCount: 0,
                skippedCount: results.filter { $0.status == .skipped }.count,
                failedCount: results.filter { $0.status == .failed }.count,
                needsRespring: needsRespring,
                needsReboot: needsReboot,
                completedPhase: phase,
                hasPendingLivePhase: phase == .preRespring && hasLivePhase,
                results: results
            )
            DispatchQueue.main.async {
                self.lastResults = results
                self.isRunning = false
                self.currentStep = ""
                mgr.logmsg("[Profile] phase=\(phase.rawValue) applied=\(summary.appliedCount) skipped=\(summary.skippedCount) failed=\(summary.failedCount)")
                completion(summary)
            }
        }
    }

    // MARK: - Pause Live Tweaks (Keep Profile)

    func pauseLiveTweaks(mgr: laramgr, completion: @escaping (TweakBatchSummary) -> Void) {
        guard !isRunning else { return }
        let snapshot = profile
        let sblWasActive = defaults.bool(forKey: "SnowBoardLiteEnabled")
        let liveWPWasActive = defaults.bool(forKey: "LiveWPEnabled")
        let pcWasActive = powercuffLevel != "off"
        let generation = mgr.lifecycleGeneration
        let canUseRC = mgr.rcready && !mgr.appInBackground && !mgr.lifecycleTeardownInFlight
            && !mgr.backgroundSuspendInFlight && mgr.sbProc != nil && !(mgr.sbProc?.isBroken ?? true)

        CyanideHomeRuntime.bootstrap()
        cySyncVarRW(mgr)

        isRunning = true
        lastRunWasReset = false
        lastRunWasPause = true
        completedSteps = 0
        totalSteps = 2
        currentStep = L("Pausing live tweaks…")
        lastResults = []

        batchQueue.async { [weak self] in
            guard let self else { return }
            var results: [TweakBatchResult] = []
            var needsRespring = false

            if canUseRC, let proc = mgr.sbProc, mgr.lifecycleGeneration == generation, ch_remote_begin_operation() {
                defer { ch_remote_end_operation() }
                ch_remote_set_session(proc)
                let cyProc = Unmanaged.passUnretained(proc).toOpaque()
                self.revertLiveTweaksLocked(snapshot: snapshot, proc: proc, cyProc: cyProc, sblWasActive: sblWasActive, liveWPWasActive: liveWPWasActive)
                if snapshot.hideIconLabelsEnabled || snapshot.homeGridEnabled || snapshot.dockColumnsEnabled || snapshot.upsideDownEnabled {
                    needsRespring = true
                }
                results.append(TweakBatchResult(name: "Live SpringBoard Tweaks", status: .restored, detail: "Paused (profile kept)"))
            } else {
                results.append(TweakBatchResult(name: "Live SpringBoard Tweaks", status: .skipped, detail: "Needs RC"))
            }

            if pcWasActive {
                if mgr.dsready {
                    let ok = "off".withCString { cy_powercuff_apply($0) }
                    results.append(TweakBatchResult(name: "Powercuff", status: ok ? .restored : .failed, detail: ok ? "Paused (set to off)" : "Failed"))
                } else {
                    results.append(TweakBatchResult(name: "Powercuff", status: .skipped, detail: "Needs Exploit"))
                }
            }

            let summary = TweakBatchSummary(
                appliedCount: 0,
                restoredCount: results.filter { $0.status == .restored }.count,
                skippedCount: results.filter { $0.status == .skipped }.count,
                failedCount: results.filter { $0.status == .failed }.count,
                needsRespring: needsRespring,
                needsReboot: false,
                completedPhase: .live,
                hasPendingLivePhase: false,
                results: results
            )
            DispatchQueue.main.async {
                self.completedSteps = self.totalSteps
                self.lastResults = results
                self.isRunning = false
                self.currentStep = ""
                completion(summary)
            }
        }
    }

    // MARK: - Reset All to Default

    func resetAllToDefault(mgr: laramgr, completion: @escaping (TweakBatchSummary) -> Void) {
        guard !isRunning else { return }
        let snapshot = profile
        let dzHadActive = !enabledDirtyZeroTweaks().isEmpty
        let otaWasDisabled = defaults.bool(forKey: "lara.ota.disabled")
        let stWasDisabled = defaults.bool(forKey: "lara.screentime.disabled")
        let sblWasActive = defaults.bool(forKey: "SnowBoardLiteEnabled")
        let liveWPWasActive = defaults.bool(forKey: "LiveWPEnabled")
        let pcWasActive = powercuffLevel != "off"
        let generation = mgr.lifecycleGeneration
        let canUseRC = mgr.rcready && !mgr.appInBackground && !mgr.lifecycleTeardownInFlight
            && !mgr.backgroundSuspendInFlight && mgr.sbProc != nil && !(mgr.sbProc?.isBroken ?? true)

        CyanideHomeRuntime.bootstrap()
        cySyncVarRW(mgr)

        isRunning = true
        lastRunWasReset = true
        lastRunWasPause = false
        completedSteps = 0
        totalSteps = 13
        currentStep = L("Restoring defaults…")
        lastResults = []

        batchQueue.async { [weak self] in
            guard let self else { return }
            var results: [TweakBatchResult] = []
            var needsRespring = false
            var needsReboot = false
            var done = 0

            func report(_ name: String, _ status: TweakBatchResult.Status, _ detail: String) {
                done += 1
                results.append(TweakBatchResult(name: name, status: status, detail: detail))
                DispatchQueue.main.async {
                    self.currentStep = name
                    self.completedSteps = done
                }
            }

            // 1. Live SpringBoard / RemoteCall reverts
            if canUseRC, let proc = mgr.sbProc, mgr.lifecycleGeneration == generation, ch_remote_begin_operation() {
                defer { ch_remote_end_operation() }
                ch_remote_set_session(proc)
                let cyProc = Unmanaged.passUnretained(proc).toOpaque()
                self.revertLiveTweaksLocked(snapshot: snapshot, proc: proc, cyProc: cyProc, sblWasActive: sblWasActive, liveWPWasActive: liveWPWasActive)
                if snapshot.lockScreenDurationEnabled { _ = ch_clear_lockscreen_duration() }
                if snapshot.hideIconLabelsEnabled || snapshot.homeGridEnabled || snapshot.dockColumnsEnabled || snapshot.upsideDownEnabled {
                    needsRespring = true
                }
                report("SpringBoard Effects", .restored, "Live patches reverted")
            }

            if pcWasActive {
                if mgr.dsready {
                    let ok = "off".withCString { cy_powercuff_apply($0) }
                    report("Powercuff", ok ? .restored : .failed, ok ? "Reset to off" : "Failed")
                } else {
                    report("Powercuff", .skipped, "Needs Exploit")
                }
            }

            // 2. VFS / SSV restores
            if self.fm.fileExists(atPath: self.homeBarBackupURL.path) {
                let r = self.restoreBackupSync(.homeBar, mgr: mgr)
                if r.needsRespring { needsRespring = true }
                report("Hide Home Bar", r.ok ? .restored : .skipped, r.message)
            }
            if self.hasFontBackups {
                let r = self.restoreBackupSync(.fonts, mgr: mgr)
                if r.needsRespring { needsRespring = true }
                report("Fonts", r.ok ? .restored : .skipped, r.message)
            }
            if self.hasSystemColorBackup {
                let r = self.restoreBackupSync(.systemColors, mgr: mgr)
                if r.needsRespring { needsRespring = true }
                report("SystemColors", r.ok ? .restored : .skipped, r.message)
            }
            if dzHadActive {
                needsReboot = true
                report("dirtyZero", .restored, "Selection cleared; reboot restores zeroed files")
            }

            // 3. Persistent /var restores
            if self.fm.fileExists(atPath: self.globalPrefsBackupURL.path) && !snapshot.liquidGlassKeys.isEmpty {
                let r = self.restoreBackupSync(.globalPrefs, mgr: mgr)
                if r.needsRespring { needsRespring = true }
                report("Liquid Glass", r.ok ? .restored : .skipped, r.message)
            }
            if PreferenceStore.shared.hasBackup(domains: Set(PrefDomain.allCases)) {
                let r = self.restoreBackupSync(.preferenceStore, mgr: mgr)
                if r.needsRespring { needsRespring = true }
                report("System/Camera/Animation Prefs", r.ok ? .restored : .skipped, r.message)
            }
            if PreferenceStore.shared.hasAnyFeatureFlagBackup {
                let r = self.restoreBackupSync(.featureFlags, mgr: mgr)
                if r.needsReboot { needsReboot = true }
                report("Feature Flags", r.ok ? .restored : .skipped, r.message)
            }
            if self.fm.fileExists(atPath: self.gestaltBackupURL.path) || self.fm.fileExists(atPath: self.mgExtrasOriginalURL.path) {
                let r = self.restoreBackupSync(.mobileGestalt, mgr: mgr)
                if r.needsRespring { needsRespring = true }
                if mgr.sbxready {
                    for (key, path) in Self.nuggetPlistKeys {
                        _ = mgr.setplistvalue(path: path, key: (key, nil), force: true)
                    }
                }
                report("MobileGestalt", r.ok ? .restored : .skipped, r.message)
            }
            if snapshot.showHiddenIconsEnabled {
                if mgr.sbxready || mgr.vfsready {
                    let res = mgr.setplistvalue(path: fileloc.globalprefs.rawValue, key: ("SBIconVisibility", nil), force: true)
                    report("Show Hidden Icons", res.ok ? .restored : .failed, res.ok ? "Preference removed" : res.message)
                } else {
                    report("Show Hidden Icons", .skipped, "Needs VFS or SBX")
                }
            }
            if snapshot.lockScreenDurationEnabled && !canUseRC {
                if mgr.sbxready || mgr.vfsready {
                    let res = mgr.setplistvalue(path: Self.lockDurationPrefsPath, key: ("SBMinimumLockscreenIdleTime", nil), force: true)
                    if res.ok { lara_flush_cfprefsd(); needsRespring = true }
                    report("Lock Screen Duration", res.ok ? .restored : .failed, res.ok ? "Preference removed" : res.message)
                } else {
                    report("Lock Screen Duration", .skipped, "Needs VFS or SBX")
                }
            }
            if otaWasDisabled {
                if mgr.vfsready {
                    let ok = ota_set_disabled(false)
                    if ok { needsReboot = true }
                    report("OTA Updates", ok ? .restored : .failed, ok ? "Enabled; reboot required" : "Failed")
                } else {
                    report("OTA Updates", .skipped, "Needs VFS")
                }
            }
            if stWasDisabled {
                if mgr.vfsready {
                    let ok = screentime_enable()
                    if ok { needsReboot = true }
                    report("Screen Time", ok ? .restored : .failed, ok ? "Enabled; reboot required" : "Failed")
                } else {
                    report("Screen Time", .skipped, "Needs VFS")
                }
            }
            if self.hasPasscodeBackups {
                let r = self.restoreBackupSync(.passcode, mgr: mgr)
                report("Passcode Theme", r.ok ? .restored : .skipped, r.message)
            }
            if self.hasPasscodeStyleBackups {
                let r = self.restoreBackupSync(.passcodeStyle, mgr: mgr)
                report("Passcode Style", r.ok ? .restored : .skipped, r.message)
            }
            if self.hasCallRecordingBackups {
                let r = self.restoreBackupSync(.callRecording, mgr: mgr)
                report("Call Recording Sound", r.ok ? .restored : .skipped, r.message)
            }
            if self.fm.fileExists(atPath: self.supervisionBackupURL.path) {
                let r = self.restoreBackupSync(.supervision, mgr: mgr)
                report("Supervision", r.ok ? .restored : .skipped, r.message)
            }
            if snapshot.watchPairingOverrideEnabled {
                if mgr.sbxready {
                    let ok = self.clearWatchPairingOverride(mgr: mgr)
                    report("Watch Pairing Override", ok ? .restored : .failed, ok ? "Keys cleared" : "Failed")
                } else {
                    report("Watch Pairing Override", .skipped, "Needs SBX")
                }
            }

            // 4. Clear saved tweak states & tweak UserDefaults (leave app settings untouched)
            self.clearInFlight()
            DispatchQueue.main.async {
                let fresh = TweakProfile()
                self.profile = fresh
                self.saveLocked(fresh)
                self.setPhase1AppliedThisBoot(false)
                self.resetTweakUserDefaults()

                let summary = TweakBatchSummary(
                    appliedCount: 0,
                    restoredCount: results.filter { $0.status == .restored }.count,
                    skippedCount: results.filter { $0.status == .skipped }.count,
                    failedCount: results.filter { $0.status == .failed }.count,
                    needsRespring: needsRespring,
                    needsReboot: needsReboot,
                    completedPhase: nil,
                    hasPendingLivePhase: false,
                    results: results
                )
                self.lastResults = results
                self.isRunning = false
                self.currentStep = ""
                mgr.logmsg("[Profile] reset all done: restored=\(summary.restoredCount) skipped=\(summary.skippedCount) failed=\(summary.failedCount)")
                completion(summary)
            }
        }
    }

    // MARK: - Backup Manager

    func inspectBackups(mgr: laramgr) -> [BackupEntry] {
        let sysReady = mgr.sbxready || mgr.vfsready
        return [
            fileBackupEntry(.mobileGestalt, urls: [gestaltBackupURL, mgExtrasOriginalURL], canRestore: mgr.sbxready),
            fileBackupEntry(.globalPrefs, urls: [globalPrefsBackupURL], canRestore: sysReady),
            dirBackupEntry(.preferenceStore, url: prefStoreBackupDir, suffix: ".plist", canRestore: sysReady),
            dirBackupEntry(.featureFlags, url: featureFlagBackupDir, suffix: ".plist", canRestore: sysReady),
            fileBackupEntry(.homeBar, urls: [homeBarBackupURL], canRestore: sysReady),
            dirBackupEntry(.fonts, url: fontsBackupDir, suffix: nil, canRestore: sysReady),
            fileBackupEntry(.systemColors, urls: [Self.systemColorBackupURL], canRestore: sysReady),
            dirBackupEntry(.passcode, url: passcodeBackupDir, suffix: nil, canRestore: mgr.sbxready),
            dirBackupEntry(.passcodeStyle, url: passcodeStyleBackupDir, suffix: ".orig", canRestore: mgr.sbxready),
            dirBackupEntry(.callRecording, url: callRecordingBackupDir, suffix: ".orig", canRestore: mgr.sbxready),
            fileBackupEntry(.supervision, urls: [supervisionBackupURL], canRestore: mgr.sbxready)
        ]
    }

    var savedBackupCount: Int {
        inspectBackups(mgr: laramgr.shared).filter { $0.exists }.count
    }

    func snapshotMissingBackups(mgr: laramgr, completion: @escaping (Int, String) -> Void) {
        batchQueue.async { [weak self] in
            guard let self else { return }
            var created = 0
            var notes: [String] = []

            if mgr.sbxready, !self.fm.fileExists(atPath: self.gestaltBackupURL.path),
               let data = try? Data(contentsOf: URL(fileURLWithPath: mgCurrentPath)), !data.isEmpty {
                if (try? data.write(to: self.gestaltBackupURL, options: .atomic)) != nil {
                    created += 1; notes.append("MobileGestalt")
                }
            }

            if (mgr.sbxready || mgr.vfsready), !self.fm.fileExists(atPath: self.globalPrefsBackupURL.path) {
                let path = PrefDomain.globalPreferences.path
                let data = (try? Data(contentsOf: URL(fileURLWithPath: path))) ?? (mgr.vfsready ? mgr.vfsread(path: path, maxSize: 8 * 1024 * 1024) : nil)
                if let data, !data.isEmpty, (try? data.write(to: self.globalPrefsBackupURL, options: .atomic)) != nil {
                    chmod(self.globalPrefsBackupURL.path, 0o644)
                    created += 1; notes.append("GlobalPreferences")
                }
            }

            if mgr.vfsready, !self.fm.fileExists(atPath: self.homeBarBackupURL.path),
               let data = mgr.vfsread(path: Self.homeBarAssetsPath, maxSize: 32 * 1024 * 1024), !data.isEmpty {
                if (try? data.write(to: self.homeBarBackupURL, options: .atomic)) != nil {
                    created += 1; notes.append("Home Bar")
                }
            }

            if (mgr.vfsready || mgr.sbxready), !self.fm.fileExists(atPath: Self.systemColorBackupURL.path) {
                let data = (try? Data(contentsOf: URL(fileURLWithPath: Self.systemColorPath))) ?? (mgr.vfsready ? mgr.vfsread(path: Self.systemColorPath, maxSize: 32 * 1024 * 1024) : nil)
                if let data, !data.isEmpty {
                    try? self.fm.createDirectory(at: Self.systemColorBackupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if (try? data.write(to: Self.systemColorBackupURL, options: .atomic)) != nil {
                        created += 1; notes.append("SystemColors")
                    }
                }
            }

            if mgr.sbxready, !self.fm.fileExists(atPath: self.supervisionBackupURL.path),
               self.fm.fileExists(atPath: Self.supervisionPlistPath),
               let data = try? Data(contentsOf: URL(fileURLWithPath: Self.supervisionPlistPath)), !data.isEmpty {
                if (try? data.write(to: self.supervisionBackupURL, options: .atomic)) != nil {
                    created += 1; notes.append("Supervision")
                }
            }

            if mgr.vfsready || mgr.sbxready {
                try? self.fm.createDirectory(at: self.fontsBackupDir, withIntermediateDirectories: true)
                var fontsAdded = 0
                for target in [laramgr.fontpath, laramgr.italicfontpath, laramgr.monofontpath] {
                    let backup = FontOverwriteSafety.backupURL(for: target)
                    guard !self.fm.fileExists(atPath: backup.path) else { continue }
                    if let data = FontOverwriteSafety.readFile(mgr, target), !data.isEmpty,
                       (try? data.write(to: backup, options: .atomic)) != nil {
                        fontsAdded += 1
                    }
                }
                if fontsAdded > 0 {
                    created += fontsAdded; notes.append("Fonts (\(fontsAdded))")
                }
            }

            let message = created > 0
                ? LF("Created %d new clean backup(s): %@", created, notes.joined(separator: ", "))
                : L("All available clean backups already exist.")
            DispatchQueue.main.async {
                self.objectWillChange.send()
                completion(created, message)
            }
        }
    }

    func restoreBackup(_ kind: BackupKind, mgr: laramgr, completion: @escaping (Bool, String, Bool, Bool) -> Void) {
        batchQueue.async { [weak self] in
            guard let self else { return }
            let r = self.restoreBackupSync(kind, mgr: mgr)
            DispatchQueue.main.async {
                self.objectWillChange.send()
                completion(r.ok, r.message, r.needsRespring, r.needsReboot)
            }
        }
    }

    private func restoreBackupSync(_ kind: BackupKind, mgr: laramgr) -> (ok: Bool, message: String, needsRespring: Bool, needsReboot: Bool) {
        switch kind {
        case .mobileGestalt:
            guard mgr.sbxready else { return (false, "Needs SBX", false, false) }
            let source = fm.fileExists(atPath: gestaltBackupURL.path) ? gestaltBackupURL : mgExtrasOriginalURL
            guard fm.fileExists(atPath: source.path) else { return (false, "No backup found", false, false) }
            do {
                let dict = try loadMutablePlistDictionary(from: source)
                let data = try verifyPlist(dict, targetPath: mgCurrentPath)
                let res = mgr.lara_overwritefile(target: mgCurrentPath, data: data, fallback_vfs: false)
                return (res.ok, res.ok ? "MobileGestalt restored" : res.message, res.ok, false)
            } catch {
                return (false, error.localizedDescription, false, false)
            }
        case .globalPrefs:
            guard mgr.sbxready || mgr.vfsready else { return (false, "Needs VFS or SBX", false, false) }
            guard fm.fileExists(atPath: globalPrefsBackupURL.path) else { return (false, "No backup found", false, false) }
            let res = restoreLiquidGlass(mgr: mgr)
            if res.ok { update { $0.liquidGlassKeys = [:] } }
            return (res.ok, res.message, res.ok, false)
        case .preferenceStore:
            guard mgr.sbxready || mgr.vfsready else { return (false, "Needs VFS or SBX", false, false) }
            let res = PreferenceStore.shared.restore(domains: Set(PrefDomain.allCases), mgr: mgr)
            return (res.ok, res.message, res.ok, false)
        case .featureFlags:
            guard mgr.sbxready || mgr.vfsready else { return (false, "Needs VFS or SBX", false, false) }
            let res = PreferenceStore.shared.restoreFeatureFlags(mgr: mgr)
            return (res.ok, res.message, false, res.ok)
        case .homeBar:
            guard mgr.sbxready || mgr.vfsready else { return (false, "Needs VFS or SBX", false, false) }
            guard let data = try? Data(contentsOf: homeBarBackupURL) else { return (false, "No backup found", false, false) }
            let res = mgr.lara_overwritefile(target: Self.homeBarAssetsPath, data: data)
            if res.ok { update { $0.hideHomeBarEnabled = false } }
            return (res.ok, res.ok ? "Assets.car restored" : res.message, res.ok, false)
        case .fonts:
            guard mgr.sbxready || mgr.vfsready else { return (false, "Needs VFS or SBX", false, false) }
            var restored = 0
            for target in Self.knownFontTargets {
                let backup = FontOverwriteSafety.backupURL(for: target)
                guard fm.fileExists(atPath: backup.path) else { continue }
                if FontOverwriteSafety.restore(mgr: mgr, target: target).ok { restored += 1 }
            }
            if restored > 0 { update { $0.appliedFonts = [:] } }
            return (restored > 0, "\(restored) font(s) restored", restored > 0, false)
        case .systemColors:
            guard mgr.sbxready || mgr.vfsready else { return (false, "Needs VFS or SBX", false, false) }
            guard hasSystemColorBackup else { return (false, "No backup found", false, false) }
            let res = mgr.lara_overwritefile(target: Self.systemColorPath, source: Self.systemColorBackupURL.path)
            if res.ok { update { $0.systemColorOverrides = [:] } }
            return (res.ok, res.ok ? "Original SystemColors restored" : res.message, res.ok, false)
        case .passcode:
            guard mgr.sbxready else { return (false, "Needs SBX", false, false) }
            guard let basePath = resolveTelephonyBasePath() else { return (false, "TelephonyUI cache not found", false, false) }
            do {
                try PasscodeThemeManager.shared.restoreAll(basePath: basePath) { mgr.logmsg($0) }
                return (true, "Original digits restored", false, false)
            } catch {
                return (false, error.localizedDescription, false, false)
            }
        case .passcodeStyle:
            guard mgr.sbxready else { return (false, "Needs SBX", false, false) }
            let mapURL = passcodeStyleBackupDir.appendingPathComponent("map.plist")
            guard let data = try? Data(contentsOf: mapURL),
                  let map = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: String] else {
                return (false, "No Passcode Style map found", false, false)
            }
            var count = 0
            for (file, target) in map {
                let backup = passcodeStyleBackupDir.appendingPathComponent(file)
                guard let img = try? Data(contentsOf: backup) else { continue }
                if mgr.lara_overwritefile(target: target, data: img).ok { count += 1 }
            }
            return (count > 0, "\(count) digit file(s) restored", false, false)
        case .callRecording:
            guard mgr.sbxready else { return (false, "Needs SBX", false, false) }
            let count = restoreCallRecordingSounds(mgr: mgr)
            if count > 0 { update { $0.callRecordingSilenced = false } }
            return (count > 0, "\(count) sound(s) restored", count > 0, false)
        case .supervision:
            guard mgr.sbxready else { return (false, "Needs SBX", false, false) }
            guard let data = try? Data(contentsOf: supervisionBackupURL) else { return (false, "No backup found", false, false) }
            let res = mgr.lara_overwritefile(target: Self.supervisionPlistPath, data: data)
            if res.ok { defaults.removeObject(forKey: "cy.supervision.originals") }
            return (res.ok, res.ok ? "Supervision plist restored" : res.message, false, false)
        }
    }

    // MARK: - Profile Export / Import

    func exportProfileFile() -> URL? {
        var strParams: [String: String] = [:]
        for k in Self.exportStringKeys { if let v = defaults.string(forKey: k) { strParams[k] = v } }
        var dblParams: [String: Double] = [:]
        for k in Self.exportDoubleKeys { if defaults.object(forKey: k) != nil { dblParams[k] = defaults.double(forKey: k) } }
        var intParams: [String: Int] = [:]
        for k in Self.exportIntKeys { if defaults.object(forKey: k) != nil { intParams[k] = defaults.integer(forKey: k) } }
        var boolParams: [String: Bool] = [:]
        for k in Self.exportBoolKeys { if defaults.object(forKey: k) != nil { boolParams[k] = defaults.bool(forKey: k) } }

        let bundle = TweakProfileBundle(
            version: 1,
            exportedAt: Date(),
            profile: profile,
            stringParams: strParams,
            doubleParams: dblParams,
            intParams: intParams,
            boolParams: boolParams,
            dirtyZeroEnabledNames: enabledDirtyZeroTweaks().map { $0.name }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(bundle) else { return nil }
        let outURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("LarpProfile-v2.0.5.json")
        guard (try? data.write(to: outURL, options: .atomic)) != nil else { return nil }
        return outURL
    }

    func importProfile(from url: URL) -> Result<Int, Error> {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let bundle = try decoder.decode(TweakProfileBundle.self, from: data)

            for (k, v) in bundle.stringParams { defaults.set(v, forKey: k) }
            for (k, v) in bundle.doubleParams { defaults.set(v, forKey: k) }
            for (k, v) in bundle.intParams { defaults.set(v, forKey: k) }
            for (k, v) in bundle.boolParams { defaults.set(v, forKey: k) }

            let enabledSet = Set(bundle.dirtyZeroEnabledNames)
            if let raw = defaults.string(forKey: "tweakArrayV2"),
               var sections = [ZeroSection](rawValue: raw) {
                for si in sections.indices {
                    for ti in sections[si].tweaks.indices {
                        sections[si].tweaks[ti].isOn = enabledSet.contains(sections[si].tweaks[ti].name)
                    }
                }
                defaults.set(sections.rawValue, forKey: "tweakArrayV2")
            }

            profile = bundle.profile
            saveLocked(bundle.profile)
            setPhase1AppliedThisBoot(false)
            clearInFlight()
            return .success(activeCount)
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Private Helpers

    private func revertLiveTweaksLocked(snapshot: TweakProfile, proc: RemoteCall, cyProc: UnsafeMutableRawPointer, sblWasActive: Bool, liveWPWasActive: Bool) {
        if snapshot.snowEnabled { _ = lara_home_snow(proc, false, 20, 4, 55, true) }
        if snapshot.animeClockEnabled { _ = lara_flexclock(proc, false, true, 92, 0, nil, false) }
        if snapshot.gravityShakeEnabled { _ = lara_gravity(proc, false, 1.0, 0.35) }
        if snapshot.statusBarColorsEnabled { _ = status_bar_apply_colors(proc, false, "{}") }
        if snapshot.islandGlowEnabled { _ = dynamic_island_apply_native(proc, false, 0, 0, 0, 18, 0.8, false) }
        if snapshot.statusClockFormatEnabled { _ = lara_status_clock(proc, false, "HH:mm") }
        if snapshot.iconShapesEnabled { _ = lara_icon_shapes(proc, false, 0) }

        if snapshot.floatingDockEnabled { _ = ch_floatingdock_stop() }
        if snapshot.dragCoefficientEnabled { _ = ch_drag_coefficient_apply(1.0) }
        if snapshot.disableAppLibrary || ch_tweak_undo_pending_i(0) { _ = ch_tweak_undo_i(0) }
        if snapshot.disableIconFlyIn || ch_tweak_undo_pending_i(1) { _ = ch_tweak_undo_i(1) }
        if snapshot.hideNewAppDots || ch_tweak_undo_pending_i(2) { _ = ch_tweak_undo_i(2) }
        if snapshot.zeroWakeAnimation || ch_tweak_undo_pending_i(3) { _ = ch_tweak_undo_i(3) }
        if snapshot.zeroBacklightFade || ch_tweak_undo_pending_i(4) { _ = ch_tweak_undo_i(4) }
        if snapshot.doubleTapToLock || ch_tweak_undo_pending_i(5) { _ = ch_tweak_undo_i(5) }
        if snapshot.appSwitcherGridEnabled { _ = ch_appswitchergrid_stop() }
        if snapshot.homeLayoutExtrasEnabled { _ = ch_layout_restore_in_session() }
        if snapshot.sbCustomizerExtrasEnabled { _ = ch_sbcustomizer_restore_home_labels() }
        if snapshot.switcherAutoCloseEnabled { _ = ch_autoclose_stop() }

        if sblWasActive { _ = cy_sbl_stop(cyProc) }
        if liveWPWasActive { _ = cy_livewp_stop(cyProc) }
        if snapshot.dynamicStageEnabled {
            _ = cy_stagestrip_stop(cyProc)
            cy_stagestrip_forget()
        }
        if snapshot.lockedPreviewsEnabled {
            _ = cy_lockedpreviews_stop(cyProc)
            cy_lockedpreviews_forget()
        }
        if snapshot.fastLockXAlwaysOn { _ = cy_fastlockx_disable_always_on(cyProc) }
        if snapshot.silentAutomationsEnabled { _ = cy_silentautomations_set(cyProc, false) }
    }

    private func fileBackupEntry(_ kind: BackupKind, urls: [URL], canRestore: Bool) -> BackupEntry {
        var count = 0
        var size: Int64 = 0
        var latest: Date?
        for url in urls {
            guard fm.fileExists(atPath: url.path),
                  let attrs = try? fm.attributesOfItem(atPath: url.path) else { continue }
            count += 1
            size += (attrs[.size] as? NSNumber)?.int64Value ?? 0
            if let date = attrs[.modificationDate] as? Date, latest == nil || date > latest! {
                latest = date
            }
        }
        return BackupEntry(id: kind, title: kind.title, exists: count > 0, fileCount: count,
                           byteSize: size, modifiedAt: latest, canRestoreNow: canRestore && count > 0,
                           requiredCapability: kind.requiredCapability)
    }

    private func dirBackupEntry(_ kind: BackupKind, url: URL, suffix: String?, canRestore: Bool) -> BackupEntry {
        let names = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []
        var count = 0
        var size: Int64 = 0
        var latest: Date?
        for name in names {
            if let suffix, !name.hasSuffix(suffix) { continue }
            let path = url.appendingPathComponent(name).path
            guard let attrs = try? fm.attributesOfItem(atPath: path) else { continue }
            let type = attrs[.type] as? FileAttributeType
            if type == .typeDirectory { continue }
            count += 1
            size += (attrs[.size] as? NSNumber)?.int64Value ?? 0
            if let date = attrs[.modificationDate] as? Date, latest == nil || date > latest! {
                latest = date
            }
        }
        return BackupEntry(id: kind, title: kind.title, exists: count > 0, fileCount: count,
                           byteSize: size, modifiedAt: latest, canRestoreNow: canRestore && count > 0,
                           requiredCapability: kind.requiredCapability)
    }

    private func resetDirtyZeroSelection() {
        guard let raw = defaults.string(forKey: "tweakArrayV2"),
              var sections = [ZeroSection](rawValue: raw) else { return }
        for si in sections.indices {
            for ti in sections[si].tweaks.indices {
                sections[si].tweaks[ti].isOn = false
            }
        }
        defaults.set(sections.rawValue, forKey: "tweakArrayV2")
    }

    private func resetTweakUserDefaults() {
        resetDirtyZeroSelection()
        defaults.set(false, forKey: "SnowBoardLiteEnabled")
        defaults.set(false, forKey: "LiveWPEnabled")
        defaults.set("off", forKey: "cy.powercuff.level")
        defaults.set(false, forKey: "lara.ota.disabled")
        defaults.set(false, forKey: "lara.screentime.disabled")

        for k in Self.exportStringKeys where k != "cy.powercuff.level" { defaults.removeObject(forKey: k) }
        for k in Self.exportDoubleKeys { defaults.removeObject(forKey: k) }
        for k in Self.exportIntKeys { defaults.removeObject(forKey: k) }
        for k in Self.exportBoolKeys { defaults.removeObject(forKey: k) }
    }

    private func reapplySystemColors(mgr: laramgr, overrides: [String: [UInt8]]) -> (ok: Bool, message: String) {
        let sourceURL = hasSystemColorBackup ? Self.systemColorBackupURL : URL(fileURLWithPath: Self.systemColorPath)
        guard var data = try? Data(contentsOf: sourceURL) else {
            return (false, "Could not read DarkStandard.car")
        }
        if !hasSystemColorBackup {
            try? fm.createDirectory(at: Self.systemColorBackupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.systemColorBackupURL, options: .atomic)
        }
        do {
            let parsed = try carparser.parse(data)
            var patched = 0
            for e in parsed {
                guard let rgba = overrides[e.name], rgba.count == 4 else { continue }
                data[e.coloroff]     = rgba[2]
                data[e.coloroff + 1] = rgba[1]
                data[e.coloroff + 2] = rgba[0]
                data[e.coloroff + 3] = rgba[3]
                patched += 1
            }
            guard patched > 0 else { return (false, "No matching color entries") }
            let tmp = NSTemporaryDirectory() + "larp_profile_patched.car"
            try data.write(to: URL(fileURLWithPath: tmp))
            defer { try? fm.removeItem(atPath: tmp) }
            let res = mgr.lara_overwritefile(target: Self.systemColorPath, source: tmp)
            return (res.ok, res.ok ? "\(patched) color(s) applied" : res.message)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private func reapplyLiquidGlass(mgr: laramgr, keys: [String: Bool]) -> (ok: Bool, message: String) {
        let path = PrefDomain.globalPreferences.path
        let currentURL = URL(fileURLWithPath: path)
        do {
            if !fm.fileExists(atPath: globalPrefsBackupURL.path) {
                try? fm.copyItem(at: currentURL, to: globalPrefsBackupURL)
                chmod(globalPrefsBackupURL.path, 0o644)
            }
            let dict = try NSMutableDictionary(contentsOf: currentURL, error: ())
            for key in Self.allLiquidGlassKeys {
                if let enabled = keys[key] {
                    if key == "SolariumAllowHDR" {
                        if !enabled { dict[key] = false } else { dict.removeObject(forKey: key) }
                    } else if enabled {
                        dict[key] = true
                    } else {
                        dict.removeObject(forKey: key)
                    }
                }
            }
            PreferenceStore.shared.flushPreferencesDaemon(for: .globalPreferences)
            let data = try verifyPlist(dict, targetPath: path)
            let res = mgr.lara_overwritefile(target: path, data: data)
            if res.ok {
                PreferenceStore.shared.flushPreferencesDaemon(for: .globalPreferences)
                lara_flush_cfprefsd()
            }
            return (res.ok, res.ok ? "\(keys.count) key(s) applied" : res.message)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private func restoreLiquidGlass(mgr: laramgr) -> (ok: Bool, message: String) {
        let path = PrefDomain.globalPreferences.path
        do {
            let restored = try NSMutableDictionary(contentsOf: globalPrefsBackupURL, error: ())
            let data = try verifyPlist(restored, targetPath: path)
            PreferenceStore.shared.flushPreferencesDaemon(for: .globalPreferences)
            let res = mgr.lara_overwritefile(target: path, data: data)
            if res.ok {
                PreferenceStore.shared.flushPreferencesDaemon(for: .globalPreferences)
                lara_flush_cfprefsd()
            }
            return (res.ok, res.ok ? "GlobalPreferences restored" : res.message)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private func callRecordingPayloadURL(base: String, ext: String) -> URL? {
        Bundle.main.url(forResource: base, withExtension: ext)
            ?? Bundle.main.url(forResource: base, withExtension: ext, subdirectory: "cyanide_status")
            ?? Bundle.main.url(forResource: base, withExtension: ext, subdirectory: "classes/cyanide_status")
    }

    private func applyCallRecordingSilence(mgr: laramgr) -> Bool {
        let payloads = [
            ("StartDisclosureWithTone.m4a", "StartDisclosureWithTone", "m4a"),
            ("StopDisclosure.caf", "StopDisclosure", "caf")
        ]
        try? fm.createDirectory(at: callRecordingBackupDir, withIntermediateDirectories: true)
        var okCount = 0
        for (name, base, ext) in payloads {
            guard let url = callRecordingPayloadURL(base: base, ext: ext),
                  let pData = try? Data(contentsOf: url) else { continue }
            let target = Self.callRecordingTargetDir + "/" + name
            let backup = callRecordingBackupDir.appendingPathComponent(name + ".orig")
            if !fm.fileExists(atPath: backup.path),
               let current = try? Data(contentsOf: URL(fileURLWithPath: target)),
               current != pData {
                try? current.write(to: backup, options: .atomic)
            }
            if mgr.lara_overwritefile(target: target, data: pData).ok { okCount += 1 }
        }
        return okCount > 0
    }

    private func restoreCallRecordingSounds(mgr: laramgr) -> Int {
        let names = ["StartDisclosureWithTone.m4a", "StopDisclosure.caf"]
        var count = 0
        for name in names {
            let target = Self.callRecordingTargetDir + "/" + name
            let backup = callRecordingBackupDir.appendingPathComponent(name + ".orig")
            guard let data = try? Data(contentsOf: backup) else { continue }
            if mgr.lara_overwritefile(target: target, data: data).ok { count += 1 }
        }
        return count
    }

    private func applyWatchPairingOverride(mgr: laramgr) -> Bool {
        let keys = [
            ("maxPairingCompatibilityVersion", defaultsInt("cy.nano.max", fallback: 99)),
            ("minPairingCompatibilityVersion", defaultsInt("cy.nano.min", fallback: 23)),
            ("minPairingCompatibilityVersionWithChipID", defaultsInt("cy.nano.minChip", fallback: 10)),
            ("minQuickSwitchCompatibilityVersion", defaultsInt("cy.nano.minQuick", fallback: 6))
        ]
        var plist = NSMutableDictionary()
        if let data = try? Data(contentsOf: URL(fileURLWithPath: Self.nanoRegistryPlistPath)),
           let parsed = try? PropertyListSerialization.propertyList(from: data, options: [.mutableContainersAndLeaves], format: nil) as? NSMutableDictionary {
            plist = parsed
        }
        for (k, v) in keys { plist[k] = v }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0) else { return false }
        let res = mgr.lara_overwritefile(target: Self.nanoRegistryPlistPath, data: data)
        if res.ok {
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: Self.nanoRegistryPlistPath)
            notify_post("com.apple.nanoregistry.pairingcompatibilityversion")
        }
        return res.ok
    }

    private func clearWatchPairingOverride(mgr: laramgr) -> Bool {
        let keys = [
            "maxPairingCompatibilityVersion",
            "minPairingCompatibilityVersion",
            "minPairingCompatibilityVersionWithChipID",
            "minQuickSwitchCompatibilityVersion"
        ]
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: Self.nanoRegistryPlistPath)),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [.mutableContainersAndLeaves], format: nil) as? NSMutableDictionary else {
            return true
        }
        var changed = false
        for k in keys where plist[k] != nil {
            plist.removeObject(forKey: k)
            changed = true
        }
        guard changed else { return true }
        guard let out = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0) else { return false }
        let res = mgr.lara_overwritefile(target: Self.nanoRegistryPlistPath, data: out)
        if res.ok {
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: Self.nanoRegistryPlistPath)
            notify_post("com.apple.nanoregistry.pairingcompatibilityversion")
        }
        return res.ok
    }

    private func resolveTelephonyBasePath() -> String? {
        for v in stride(from: 15, through: 8, by: -1) {
            let candidate = "/var/mobile/Library/Caches/TelephonyUI-\(v)"
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
        }
        return nil
    }

    private func selectedSnowBoardThemeName() -> String {
        var buf = cyCStringBuffer(256)
        cy_sbl_selected_name(&buf, buf.count)
        let name = cyString(from: buf)
        return name.isEmpty ? "Selected theme" : name
    }

    private func defaultsDouble(_ key: String, fallback: Double) -> Double {
        guard defaults.object(forKey: key) != nil else { return fallback }
        return defaults.double(forKey: key)
    }

    private func defaultsInt(_ key: String, fallback: Int) -> Int {
        guard defaults.object(forKey: key) != nil else { return fallback }
        return defaults.integer(forKey: key)
    }

    private func isRemoteCallFailure(_ result: String) -> Bool {
        let first = result.components(separatedBy: .newlines).first?.lowercased() ?? ""
        return first.contains("failed") || first.contains("could not") ||
            first.contains("unavailable") || first.contains("invalid") ||
            first.contains("not ready") || first.contains("not initialized") ||
            first.hasPrefix("anime clock:") || first.hasPrefix("status bar:") ||
            first.hasPrefix("status live:") || first.contains("-> -1")
    }

    static func hexToRGB(_ hex: String) -> (Double, Double, Double) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        let value = UInt32(cleaned, radix: 16) ?? 0xAF52DE
        return (
            Double((value >> 16) & 255) / 255.0,
            Double((value >> 8) & 255) / 255.0,
            Double(value & 255) / 255.0
        )
    }
}
