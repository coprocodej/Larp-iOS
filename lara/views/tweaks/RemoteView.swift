//
//  RemoteView.swift
//  lara
//
//  Created by ruter on 17.04.26.
//

import SwiftUI

struct RemoteView: View {
    @ObservedObject var mgr: laramgr
    @ObservedObject private var profileStore = TweakProfileStore.shared
    @AppStorage("statusBarTimeFormat") private var statusBarTimeFormat: String = "HH:mm"
    @State private var statusClockResult = ""
    @State private var running: Bool = false
    @AppStorage("rcDockUnlimited") private var rcdockunlimited: Bool = false

    @AppStorage("nativeIslandGlowRadius") private var islandGlowRadius = 18.0
    @AppStorage("nativeIslandGlowOpacity") private var islandGlowOpacity = 0.8

    @AppStorage("nativeIslandGlowKeepVisible") private var islandGlowKeepVisible = true

    @AppStorage("statusTintWiFi") private var statusTintWiFi = "#39D5FF"
    @AppStorage("statusTintCellular") private var statusTintCellular = "#A783FF"
    @AppStorage("statusTintNetwork") private var statusTintNetwork = "#FFB755"
    @AppStorage("statusTintBattery") private var statusTintBattery = "#4BDF88"
    @AppStorage("statusTintClock") private var statusTintClock = "#FFFFFF"
    @State private var statusColorsResult = ""

    @AppStorage("animeClockAnimated") private var animeClockAnimated = true
    @AppStorage("animeClockSeconds") private var animeClockSeconds = false
    @AppStorage("animeClockScale") private var animeClockScale = 1.0
    @AppStorage("animeClockTintEnabled") private var animeClockTintEnabled = false
    @AppStorage("animeClockTintHex") private var animeClockTintHex = "#FF9500"
    @AppStorage("animeClockOffset") private var animeClockOffset = 0.0
    @State private var animeClockResult = ""

    @AppStorage("homeSnowDensity") private var homeSnowDensity = 20.0
    @AppStorage("homeSnowSize") private var homeSnowSize = 4.0
    @AppStorage("homeSnowSpeed") private var homeSnowSpeed = 55.0
    @AppStorage("homeSnowFillScreen") private var homeSnowFillScreen = true
    @State private var homeSnowResult = ""

    private var dockMaxColumns: Int { rcdockunlimited ? 50 : 10 }

    private var snowOn: Binding<Bool> {
        Binding(
            get: { profileStore.profile.snowEnabled },
            set: { v in
                profileStore.update { $0.snowEnabled = v }
                applyHomeSnow(enabled: v)
            }
        )
    }

    private var clockOn: Binding<Bool> {
        Binding(
            get: { profileStore.profile.animeClockEnabled },
            set: { v in
                profileStore.update { $0.animeClockEnabled = v }
                applyAnimeClock(enabled: v)
            }
        )
    }

    private var glowOn: Binding<Bool> {
        Binding(
            get: { profileStore.profile.islandGlowEnabled },
            set: { v in
                profileStore.update { $0.islandGlowEnabled = v }
                applyIslandGlow(enabled: v)
            }
        )
    }

    private var colorsOn: Binding<Bool> {
        Binding(
            get: { profileStore.profile.statusBarColorsEnabled },
            set: { v in
                profileStore.update { $0.statusBarColorsEnabled = v }
                applyStatusBarColors(enabled: v)
            }
        )
    }

    private var clockFmtOn: Binding<Bool> {
        Binding(
            get: { profileStore.profile.statusClockFormatEnabled },
            set: { v in
                profileStore.update { $0.statusClockFormatEnabled = v }
                run(v ? "Status Bar Time Format" : "Restore Status Clock") {
                    let result = lara_status_clock(mgr.sbProc, v, statusBarTimeFormat) ?? "No result"
                    DispatchQueue.main.async { statusClockResult = result }
                    return result
                }
            }
        )
    }

    private var islandGlowColorHexBinding: Binding<String> {
        Binding(
            get: { profileStore.profile.islandGlowColorHex },
            set: { hex in profileStore.update { $0.islandGlowColorHex = hex } }
        )
    }

    private var hsColumnsBinding: Binding<Int> {
        Binding(
            get: { profileStore.profile.homeGridColumns },
            set: { val in profileStore.update { $0.homeGridColumns = val } }
        )
    }

    private var hsRowsBinding: Binding<Int> {
        Binding(
            get: { profileStore.profile.homeGridRows },
            set: { val in profileStore.update { $0.homeGridRows = val } }
        )
    }

    private var dockColumnsBinding: Binding<Int> {
        Binding(
            get: { profileStore.profile.dockColumns },
            set: { val in profileStore.update { $0.dockColumns = val } }
        )
    }

    var body: some View {
        List {
            homeSnowSection
            animeClockSection
            gravitySection
            statusBarColorsSection
            islandGlowSection
            statusTimeFormatSection
            layoutSection
            euSection
            extrasSection
        }
        .navigationTitle(Text(L("Effects")))
    }

    // MARK: - Home Screen Snow

    private var homeSnowSection: some View {
        Section {
            Toggle(L("Snow on"), isOn: snowOn)
            sliderRow(L("Density"), $homeSnowDensity, 8...40, 1, "\(Int(homeSnowDensity))")
            sliderRow(L("Flake size"), $homeSnowSize, 2...8, 1, "\(Int(homeSnowSize)) pt")
            sliderRow(L("Fall speed"), $homeSnowSpeed, 25...120, 5, "\(Int(homeSnowSpeed))")
            Toggle(L("Fill whole screen"), isOn: $homeSnowFillScreen)
            if profileStore.profile.snowEnabled {
                Button(L("Apply changes")) { applyHomeSnow(enabled: true) }
            }
            if !homeSnowResult.isEmpty { Text(homeSnowResult).font(.footnote) }
        } header: {
            HeaderLabel(text: "Home Screen Snow", icon: "snowflake")
        } footer: {
            Text("Fill whole screen spawns flakes throughout the screen; turn it off for snowfall from the top. Snow does not block touches. Apply, then return Home. Particle density is limited automatically. Turn the switch off to stop the effect; reapply after a respring.")
        }
        .disabled(!mgr.rcready || running)
    }

    // MARK: - Anime Clock

    private var animeClockSection: some View {
        Section {
            Toggle(L("Anime clock on"), isOn: clockOn)
            Toggle(L("Animated characters"), isOn: $animeClockAnimated)
            Toggle(L("Show seconds"), isOn: $animeClockSeconds)
            sliderRow(L("Size"), $animeClockScale, 0.6...1.6, 0.05, "\(Int((animeClockScale * 100).rounded()))%")
            Toggle(L("Tint characters"), isOn: $animeClockTintEnabled)
            if animeClockTintEnabled {
                ColorPicker(L("Tint color"), selection: colorBinding($animeClockTintHex), supportsOpacity: false)
            }
            sliderRow(L("Vertical offset"), $animeClockOffset, -100...140, 2, "\(Int(animeClockOffset)) pt")
            if profileStore.profile.animeClockEnabled {
                Button(L("Apply changes")) { applyAnimeClock(enabled: true) }
            }
            if !animeClockResult.isEmpty { Text(animeClockResult).font(.footnote).textSelection(.enabled) }
        } header: {
            HeaderLabel(text: "Anime Clock", icon: "clock")
        } footer: {
            Text("Animated lock-screen characters with optional seconds and adjustable size, position, and tint. Keeps your date. Turn on, then lock the phone. Artwork: tr3tol/FlexClock; original artists retain their rights.")
        }
        .disabled(!mgr.rcready || running)
    }

    // MARK: - Gravity

    private var gravitySection: some View {
        Section {
            Button(L("Arm Shake Toggle")) {
                profileStore.update { $0.gravityShakeEnabled = true }
                run("Shake Toggle") { lara_gravity_toggle(mgr.sbProc) ?? "No result" }
            }
            Button(L("Restore Icons")) {
                profileStore.update { $0.gravityShakeEnabled = false }
                run("Restore Icons") { lara_gravity(mgr.sbProc, false, 1.0, 0.35) ?? "No result" }
            }
            Button(L("Shake Diagnostics")) {
                run("Shake Diagnostics") { lara_gravity_shake_diagnostics(mgr.sbProc) ?? "No result" }
            }
        } header: {
            HeaderLabel(text: "Gravity", icon: "arrow.down.to.line")
        } footer: {
            Text("Arm Shake Toggle to drop and smoothly restore icons with separate shakes. Wait a second between shakes. Restore Icons turns off physics and motion monitoring.")
        }
        .disabled(!mgr.rcready || running)
    }

    // MARK: - Status Bar Colors

    private var statusBarColorsSection: some View {
        Section {
            Toggle(L("Status bar colors on"), isOn: colorsOn)
            ColorPicker(L("Wi-Fi"), selection: colorBinding($statusTintWiFi), supportsOpacity: false)
            ColorPicker(L("Cellular signal"), selection: colorBinding($statusTintCellular), supportsOpacity: false)
            ColorPicker(L("5G / LTE"), selection: colorBinding($statusTintNetwork), supportsOpacity: false)
            ColorPicker(L("Battery"), selection: colorBinding($statusTintBattery), supportsOpacity: false)
            ColorPicker(L("Clock"), selection: colorBinding($statusTintClock), supportsOpacity: false)
            if profileStore.profile.statusBarColorsEnabled {
                Button(L("Apply changes")) { applyStatusBarColors(enabled: true) }
            }
            if !statusColorsResult.isEmpty {
                Text(statusColorsResult).font(.footnote).textSelection(.enabled)
            }
        } header: {
            HeaderLabel(text: "Status Bar Colors", icon: "paintpalette")
        } footer: {
            Text("Colors apply to the SpringBoard status bar on the Home Screen. Battery percentage keeps its system appearance. Clock, Silent Mode and Focus share one color. If a silent or Focus icon appears later, tap Apply changes again. Turn off to restore system colors.")
        }
        .disabled(!mgr.rcready || running)
    }

    // MARK: - Dynamic Island Glow

    private var islandGlowSection: some View {
        Section {
            Toggle(L("Island glow on"), isOn: glowOn)
            Toggle(L("Keep glow visible"), isOn: $islandGlowKeepVisible)
            ColorPicker(L("Glow color"), selection: colorBinding(islandGlowColorHexBinding), supportsOpacity: false)
            sliderRow(L("Radius"), $islandGlowRadius, 1...40, 1, "\(Int(islandGlowRadius)) pt")
            sliderRow(islandGlowKeepVisible ? L("Minimum intensity") : L("Intensity"),
                      $islandGlowOpacity, 0...1, 0.05, "\(Int(islandGlowOpacity * 100))%")
            if profileStore.profile.islandGlowEnabled {
                Button(L("Apply changes")) { applyIslandGlow(enabled: true) }
            }
        } header: {
            HeaderLabel(text: "Dynamic Island Glow", icon: "capsule")
        } footer: {
            Text("Choose the glow color, softness, and intensity. Keep glow visible maintains the effect while the Island changes shape. Disable other Island glow effects first.")
        }
        .disabled(!mgr.rcready || running)
    }

    // MARK: - Status Bar Time Format

    private var statusTimeFormatSection: some View {
        Section {
            Toggle(L("Custom time format on"), isOn: clockFmtOn)
            TextField(L("Date format (e.g. HH:mm:ss)"), text: $statusBarTimeFormat)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button(L("Use HH:mm:ss")) { statusBarTimeFormat = "HH:mm:ss" }
            if profileStore.profile.statusClockFormatEnabled {
                Button(L("Apply changes")) {
                    run("Status Bar Time Format") {
                        let result = lara_status_clock(mgr.sbProc, true, statusBarTimeFormat) ?? "No result"
                        DispatchQueue.main.async { statusClockResult = result }
                        return result
                    }
                }
            }
            if !statusClockResult.isEmpty {
                Text(statusClockResult).font(.footnote).textSelection(.enabled)
            }
        } header: {
            HeaderLabel(text: "Status Bar Time Format", icon: "clock.badge")
        } footer: {
            Text("Formats with seconds refresh every second in SpringBoard. Turn off to stop the timer and return the original format. Reapply after respring. Status bars inside apps may use their own clock.")
        }
        .disabled(!mgr.rcready || running)
    }

    // MARK: - Layout (SpringBoard / Home Screen)

    private var layoutSection: some View {
        Section {
            Button {
                profileStore.update { $0.hideIconLabelsEnabled = true }
                run("Hide Icon Labels") {
                    let hidden = hide_icon_labels(mgr.sbProc)
                    return "hide_icon_labels() -> \(hidden)"
                }
            } label: {
                Text(L("Hide Icon Labels"))
            }

            Stepper(value: hsColumnsBinding, in: 1...10) {
                HStack {
                    Text(L("Home screen columns"))
                    Spacer()
                    Text("\(profileStore.profile.homeGridColumns)").foregroundColor(.secondary).monospacedDigit()
                }
            }
            Stepper(value: hsRowsBinding, in: 1...10) {
                HStack {
                    Text(L("Home screen rows"))
                    Spacer()
                    Text("\(profileStore.profile.homeGridRows)").foregroundColor(.secondary).monospacedDigit()
                }
            }
            Button {
                let cols = profileStore.profile.homeGridColumns
                let rows = profileStore.profile.homeGridRows
                run("Patch Home Screen Grid \(cols)x\(rows)") {
                    let ok = patch_homescreen_grid(mgr.sbProc, Int32(cols), Int32(rows))
                    if ok {
                        profileStore.update { $0.homeGridEnabled = true }
                    }
                    return ok
                        ? "patch_homescreen_grid(\(cols), \(rows)) -> ok"
                        : "patch_homescreen_grid(\(cols), \(rows)) -> failed"
                }
            } label: {
                Text(L("Apply Home Screen Grid"))
            }

            Stepper(value: dockColumnsBinding, in: 1...dockMaxColumns) {
                HStack {
                    Text(L("Dock columns"))
                    Spacer()
                    Text("\(profileStore.profile.dockColumns)").foregroundColor(.secondary).monospacedDigit()
                }
            }
            .onChange(of: rcdockunlimited) { _ in
                if !rcdockunlimited, profileStore.profile.dockColumns > 10 {
                    profileStore.update { $0.dockColumns = 10 }
                }
            }
            Button {
                let cols = profileStore.profile.dockColumns
                run("Apply Dock Columns=\(cols)") {
                    let result = set_dock_icon_count(mgr.sbProc, Int32(cols))
                    if result == 0 {
                        profileStore.update { $0.dockColumnsEnabled = true }
                    }
                    return result == 0
                        ? "set_dock_icon_count(\(cols)) -> ok"
                        : "set_dock_icon_count(\(cols)) -> failed (\(result))"
                }
            } label: {
                Text(L("Apply Dock Columns"))
            }

            Button {
                run("Enable Upside Down") {
                    let result = enable_upside_down(mgr.sbProc)
                    if result == 0 {
                        profileStore.update { $0.upsideDownEnabled = true }
                    }
                    return result == 0
                        ? "enable_upside_down() -> ok"
                        : "enable_upside_down() -> failed (\(result))"
                }
            } label: {
                Text(L("Enable Upside Down"))
            }
        } header: {
            HeaderLabel(text: "Layout", icon: "square.grid.3x3")
        }
        .disabled(!mgr.rcready || running)
    }

    // MARK: - EU / Japan marketplace

    @ViewBuilder private var euSection: some View {
        if #available(iOS 17.4, *) {
            Section {
                Button {
                    mgr.rcinitDaemon(serviceName: "com.apple.xpc.amsaccountsd", process: "amsaccountsd", migbypass: false) { proc in
                        guard let proc else {
                            mgr.logmsg("rc init failed")
                            return
                        }
                        mgr.logmsg("rc init succeeded!")
                        mgr.eligibilitystate = euenabler_overwrite_eligibility(proc) == 0
                        mgr.logmsg("overwrite_eligibility() returned: \(mgr.eligibilitystate! ? "success" : "failure")")
                        proc.destroy()
                    }
                } label: {
                    HStack {
                        Text(L("Overwrite eligibility (one time setup)"))
                        if let state = mgr.eligibilitystate {
                            Spacer()
                            if state {
                                Image(systemName: "checkmark.circle").foregroundColor(.green)
                            } else {
                                Image(systemName: "xmark.circle").foregroundColor(.red)
                            }
                        }
                    }
                }
                .disabled(mgr.eligibilitystate ?? false)

                Button {
                    mgr.eu1progress = 0.0
                    mgr.eu2progress = 0.0
                    mgr.eu1running = true
                    mgr.eu2running = true
                    mgr.rcinitDaemon(serviceName: "com.apple.managedappdistributiond.xpc", process: "managedappdistributiond", migbypass: false) { proc in
                        guard let proc else {
                            mgr.logmsg("rc init failed")
                            mgr.eu1running = false
                            return
                        }
                        mgr.logmsg("rc init succeeded!")
                        euenabler_override_country_code(proc) { progress in
                            DispatchQueue.main.async {
                                self.mgr.eu1progress = progress
                            }
                        }
                        proc.destroy()
                        DispatchQueue.main.async {
                            mgr.eu1running = false
                        }
                    }
                    // fix unable to load app info
                    mgr.rcinitDaemon(serviceName: "com.apple.appstorecomponentsd.xpc", process: "appstorecomponentsd", migbypass: false) { proc in
                        guard let proc else {
                            mgr.logmsg("rc init failed")
                            mgr.eu2running = false
                            return
                        }
                        mgr.logmsg("rc init succeeded!")
                        euenabler_override_country_code(proc) { progress in
                            DispatchQueue.main.async {
                                self.mgr.eu2progress = progress
                            }
                        }
                        proc.destroy()
                        DispatchQueue.main.async {
                            mgr.eu2running = false
                        }
                    }
                } label: {
                    HStack {
                        if mgr.eu1running || mgr.eu2running {
                            ProgressView(value: (mgr.eu1progress + mgr.eu2progress)/2)
                                .progressViewStyle(.circular)
                                .frame(width: 18, height: 18)
                            Text(L("Running..."))
                            Spacer()
                            Text("\(Int((mgr.eu1progress + mgr.eu2progress)/2 * 100))%")
                        } else {
                            Text(L("Enable Spoof EU Region"))
                            Spacer()
                            if mgr.eu1progress + mgr.eu2progress == 2 {
                                Image(systemName: "checkmark.circle").foregroundColor(.green)
                            } else if mgr.dsattempted && mgr.dsfailed {
                                Image(systemName: "xmark.circle").foregroundColor(.red)
                            }
                        }
                    }
                }
                .disabled(mgr.eu1running || mgr.eu2running || mgr.eu1progress+mgr.eu2progress == 2)
            } header: {
                HeaderLabel(text: "EU / Japan Marketplace", icon: "globe")
            } footer: {
                Text("Enables installing of EU/Japan Marketplace apps.")
            }
            .disabled(isdebugged() || mgr.rcrunning || !mgr.rcready)
        }
    }

    // MARK: - Extras (YouTube)

    private var extrasSection: some View {
        Section {
            Button {
                if mgr.ytProc == nil {
                    mgr.ytProc = RemoteCall(process: "youtube", useMigFilterBypass: false)
                }
                if let yt = mgr.ytProc {
                    youtube_tweak(yt)
                } else {
                    mgr.logmsg("(rc) youtube remote call failed")
                }
            } label: {
                Text(L("Generic Youtube Tweaks"))
            }
            .disabled(!mgr.rcready)
        } header: {
            HeaderLabel(text: "Tools", icon: "wrench.and.screwdriver")
        }
    }

    // MARK: - Small helpers

    @ViewBuilder
    private func sliderRow(_ title: String, _ value: Binding<Double>,
                           _ range: ClosedRange<Double>, _ step: Double,
                           _ caption: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(caption).foregroundColor(.secondary).monospacedDigit()
            }
            Slider(value: value, in: range, step: step)
        }
    }

    private func applyHomeSnow(enabled: Bool) {
        run(enabled ? "Home Screen Snow" : "Remove Snow") {
            lara_home_snow(mgr.sbProc, enabled, homeSnowDensity, homeSnowSize, homeSnowSpeed, homeSnowFillScreen) ?? "Snow failed: no result."
        } onComplete: { result in
            homeSnowResult = isRemoteCallFailure(result) ? "Could not update the snow." : enabled ? "Snow applied. Return Home." : "Snow removed."
        }
    }

    private func applyAnimeClock(enabled: Bool) {
        let height = 92.0 * animeClockScale
        let tint: String? = animeClockTintEnabled ? animeClockTintHex : nil
        run(enabled ? "Anime Clock" : "Restore Clock") {
            lara_flexclock(mgr.sbProc, enabled, animeClockAnimated, height, animeClockOffset, tint, animeClockSeconds) ?? "Anime Clock: failed to apply."
        } onComplete: { result in
            animeClockResult = isRemoteCallFailure(result) ? "Could not update the clock." : enabled ? "Clock applied." : "Stock clock restored."
        }
    }

    private func colorBinding(_ hex: Binding<String>) -> Binding<Color> {
        Binding {
            let value = UInt32(hex.wrappedValue.dropFirst(), radix: 16) ?? 0xFFFFFF
            return Color(red: Double((value >> 16) & 255) / 255,
                         green: Double((value >> 8) & 255) / 255,
                         blue: Double(value & 255) / 255)
        } set: { color in
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return }
            let components = [r, g, b].map { Int((min(1, max(0, $0)) * 255).rounded()) }
            hex.wrappedValue = String(format: "#%02X%02X%02X", components[0], components[1], components[2])
        }
    }

    private func applyStatusBarColors(enabled: Bool) {
        let palette = ["wifi": statusTintWiFi, "cellular": statusTintCellular,
                       "network": statusTintNetwork, "battery": statusTintBattery,
                       "clock": statusTintClock]
        guard let data = try? JSONSerialization.data(withJSONObject: palette),
              let json = String(data: data, encoding: .utf8) else { return }
        run(enabled ? "Status Bar Colors" : "Restore Status Bar Colors") {
            status_bar_apply_colors(mgr.sbProc, enabled, json) ?? "Status bar: failed to apply."
        } onComplete: { result in
            statusColorsResult = isRemoteCallFailure(result) ? "Could not update the colors." : enabled ? "Colors applied to SpringBoard." : "System colors restored."
        }
    }

    private func applyIslandGlow(enabled: Bool) {
        let (r, g, b) = TweakProfileStore.hexToRGB(profileStore.profile.islandGlowColorHex)
        let radius = islandGlowRadius, opacity = islandGlowOpacity, keepVisible = islandGlowKeepVisible
        run(enabled ? "Dynamic Island Glow" : "Restore Island Shadow") {
            dynamic_island_apply_native(mgr.sbProc, enabled, r, g, b, radius, opacity, keepVisible) ?? "Island Glow: failed to apply."
        }
    }

    private func run(_ name: String, _ work: @escaping () -> String, onComplete: ((String) -> Void)? = nil) {
        guard mgr.rcready, !running else { return }
        running = true
        mgr.logmsg("(rc) \(name)...")

        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
            DispatchQueue.main.async {
                self.mgr.logmsg("(rc) \(result)")
                onComplete?(result)
                if self.isRemoteCallFailure(result) {
                    Alertinator.shared.alert(title: LF("%@ Failed", name), body: result)
                }
                self.running = false
            }
        }
    }

    private func isRemoteCallFailure(_ result: String) -> Bool {
        let first = result.components(separatedBy: .newlines).first?.lowercased() ?? ""
        return first.contains("failed") || first.contains("could not") ||
            first.contains("unavailable") || first.contains("invalid") ||
            first.contains("not ready") || first.contains("not initialized") ||
            first.hasPrefix("anime clock:") || first.hasPrefix("status bar:") ||
            first.hasPrefix("status live:") || first.contains("-> -1")
    }
}
