//
//  CGMSetupView.swift
//  DiabetesHbA1cPrediction
//
//  Presented as a sheet from the Glucose tab toolbar.
//  Guides the user through the three supported CGM data paths:
//    1. Zukka (recommended) — near real-time via BLE → HealthKit
//    2. Official Dexcom G7 app → Apple Health (3-hour batch delay)
//    3. Manual finger-stick entry (no CGM hardware required)
//
//  No diagnostic or predictive language — App Store compliant.
//

import SwiftUI

struct CGMSetupView: View {

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    @State private var expandedPath: CGMPath? = .guideMe

    enum CGMPath: CaseIterable {
        // Order here drives the on-screen order (via allCases). The direct
        // Bluetooth glucometer path leads; the Manual entry card was removed
        // (it isn't a BGM/CGM data path).
        case guideMe, zukka, dexcomHealth, libre3

        var title: String {
            switch self {
            case .guideMe:      return "Bluetooth Glucometer (BGM) — Direct to Apple Health"
            case .zukka:        return "Dexcom G7 CGM — Direct to Apple Health w/ Zukka software"
            case .dexcomHealth: return "Dexcom G7 CGM — Via Dexcom App to Apple Health"
            case .libre3:       return "Abbott Libre3 — Via Libre App to Apple Health"
            }
        }

        var subtitle: String {
            switch self {
            case .guideMe:      return "Accu-Chek Guide Me (investigating support for other BGM)"
            case .zukka:        return "Near real-time without Dexcom app"
            case .dexcomHealth: return "Up to 3-hour batch delay; data shared with Dexcom"
            case .libre3:       return "Up to 3-hour batch delay; data shared with Abbott"
            }
        }

        var icon: String {
            switch self {
            case .guideMe:      return "dot.radiowaves.left.and.right"
            case .zukka:        return "wave.3.right.circle.fill"
            case .dexcomHealth: return "heart.text.clipboard.fill"
            case .libre3:       return "waveform.path.ecg.rectangle.fill"
            }
        }

        var iconColor: Color {
            switch self {
            case .guideMe:      return .indigo
            case .zukka:        return .blue
            case .dexcomHealth: return .green
            case .libre3:       return .teal
            }
        }
    }

    // MARK: - Body

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    headerCard
                    ForEach(CGMPath.allCases, id: \.title) { path in
                        pathCard(path)
                    }
                    Spacer(minLength: 24)
                }
                .padding(.horizontal)
                .padding(.top, 8)
            }
            .navigationTitle("BT Glucometer/CGM Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    // MARK: - Header card

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    BluetoothRune()
                        .stroke(Color.indigo,
                                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .frame(width: 14, height: 21)
                        .accessibilityLabel("Bluetooth glucometer")
                    Text("/")
                        .font(.title3)
                        .foregroundColor(.secondary)
                    Image(systemName: "sensor.tag.radiowaves.forward.fill")
                        .font(.title3)
                        .foregroundColor(.blue)
                        .accessibilityLabel("CGM sensor")
                }
                Text("Connect your BGM/CGM")
                    .font(.headline)
            }
            Text("Diabetes Feast reads glucose data from Apple Health. Choose how you'd like to get your BGM or CGM readings into Apple Health.")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGray6))
        .cornerRadius(12)
    }

    // MARK: - Path card

    private func pathCard(_ path: CGMPath) -> some View {
        let isExpanded = expandedPath == path

        return VStack(spacing: 0) {
            // Header row — always visible
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    expandedPath = isExpanded ? nil : path
                }
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(path.iconColor.opacity(0.12))
                            .frame(width: 40, height: 40)
                        Image(systemName: path.icon)
                            .font(.system(size: 18))
                            .foregroundColor(path.iconColor)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        // path.title/subtitle are runtime String values (from
                        // the enum's computed properties), not literals, so
                        // they need explicit LocalizedStringKey wrapping to
                        // reach the String Catalog.
                        Text(LocalizedStringKey(path.title))
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            .foregroundColor(.primary)
                        Text(LocalizedStringKey(path.subtitle))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Spacer()

                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding()
            }
            .buttonStyle(.plain)

            // Expanded detail
            if isExpanded {
                Divider().padding(.horizontal)
                pathDetail(path)
                    .padding()
            }
        }
        .background(Color(.systemBackground))
        .cornerRadius(12)
        .shadow(color: Color.black.opacity(0.06), radius: 4, x: 0, y: 2)
    }

    // MARK: - Path detail content

    @ViewBuilder
    private func pathDetail(_ path: CGMPath) -> some View {
        switch path {
        case .guideMe:
            guideMeDetail
        case .zukka:
            zukkaDetail
        case .dexcomHealth:
            dexcomHealthDetail
        case .libre3:
            libre3Detail
        }
    }

    // MARK: - Zukka detail

    private var zukkaDetail: some View {
        VStack(alignment: .leading, spacing: 14) {
            infoBox(
                icon: "info.circle",
                color: .blue,
                text: "Zukka connects directly to your Dexcom G7 sensor over Bluetooth and writes readings to Apple Health every 5 minutes. Diabetes Feast then reads them automatically."
            )

            Text("Setup steps")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)
                .textCase(.uppercase)

            stepRow(number: 1, text: "Install Zukka from the App Store")
            stepRow(number: 2, text: "Open Zukka and follow its sensor pairing instructions — you'll need to forget the sensor in Bluetooth settings first, then let Zukka pair")
            stepRow(number: 3, text: "In Zukka settings, confirm Apple Health writing is enabled")
            stepRow(number: 4, text: "Return here and tap Sync on the Glucose tab — your readings will appear")

            HStack(spacing: 10) {
                actionButton(
                    label: "Get Zukka",
                    icon: "arrow.down.app.fill",
                    color: .blue
                ) {
                    openURL(URL(string: "https://apps.apple.com/us/app/zukka/id6743448282")!)
                }

                actionButton(
                    label: "Open Settings",
                    icon: "gear",
                    color: .gray
                ) {
                    openURL(URL(string: UIApplication.openSettingsURLString)!)
                }
            }

            infoBox(
                icon: "exclamationmark.triangle",
                color: .orange,
                text: "Zukka must remain active in the background while your sensor is in use. Enable Background App Refresh for Zukka in iOS Settings."
            )
        }
    }

    // MARK: - Direct Bluetooth meter detail

    private var guideMeDetail: some View {
        VStack(alignment: .leading, spacing: 14) {
            infoBox(
                icon: "info.circle",
                color: .indigo,
                text: "Diabetes Feast can connect directly to the Accu-Chek Guide Me glucometer using Bluetooth to import stored finger-stick readings straight into Apple Health and Diabetes Feast — without using the manufacturer's app."
            )

            Text("How to connect")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)
                .textCase(.uppercase)

            stepRow(number: 1, text: "Switch your Accu-Chek Guide Me on and enable Bluetooth, as described in the meter's user guide")
            stepRow(number: 2, text: "Tap Open Glucometer Connection below, then Scan & Connect")
            stepRow(number: 3, text: "When iOS shows its pairing request, confirm it — Diabetes Feast never sees your PIN")
            stepRow(number: 4, text: "Readings stored in the meter are written to Apple Health automatically and shown on the Diabetes Feast Glucose chart and list")

            NavigationLink {
                GlucoseMeterView()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                    Text("Open Glucometer Connection")
                        .fontWeight(.semibold)
                }
                .font(.body)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(Color.indigo)
                .clipShape(Capsule())
            }
            .padding(.top, 4)
        }
    }

    // MARK: - Dexcom App + Apple Health detail

    private var dexcomHealthDetail: some View {
        VStack(alignment: .leading, spacing: 14) {
            infoBox(
                icon: "clock",
                color: .green,
                text: "The official Dexcom G7 app syncs glucose readings to Apple Health in 3-hour batches. Diabetes Feast reads them automatically once they arrive. This path requires no extra apps but data will be up to 3 hours behind."
            )

            Text("Setup steps")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)
                .textCase(.uppercase)

            stepRow(number: 1, text: "Install the official Dexcom G7 app from the App Store and complete sensor setup")
            stepRow(number: 2, text: "In the Dexcom G7 app, go to Connections → Apple Health → tap Activate")
            stepRow(number: 3, text: "On the Health permissions screen that appears, enable Blood Glucose and tap Allow")
            stepRow(number: 4, text: "Open Diabetes Feast and grant HealthKit permission when prompted")
            stepRow(number: 5, text: "Glucose readings will begin appearing within 3 hours of your next sensor reading")

            HStack(spacing: 10) {
                actionButton(
                    label: "Get Dexcom G7 App",
                    icon: "arrow.down.app.fill",
                    color: .green
                ) {
                    openURL(URL(string: "https://apps.apple.com/us/app/dexcom-g7/id1569432518")!)
                }

                actionButton(
                    label: "Open Health",
                    icon: "heart.fill",
                    color: .pink
                ) {
                    // Opens the Health app directly
                    if let url = URL(string: "x-apple-health://") {
                        openURL(url)
                    }
                }
            }

            infoBox(
                icon: "info.circle",
                color: .secondary,
                text: "Because data arrives in batches, post-meal glucose correlations in Diabetes Feast may not appear until several hours after a meal. For timely meal analysis, consider using Zukka instead."
            )
        }
    }

    // MARK: - Libre 3 / Lingo detail

    private var libre3Detail: some View {
        VStack(alignment: .leading, spacing: 14) {
            infoBox(
                icon: "info.circle",
                color: .teal,
                text: "There are two ways to get Libre 3 / Lingo readings into Apple Health. The official LibreLink/Lingo app syncs in batches. Zukka can also follow your Libre 3 readings through Abbott's LibreLinkUp cloud service — faster, but still cloud-polled rather than a direct Bluetooth connection, since Abbott does not allow third-party apps to read Libre 3 over Bluetooth."
            )

            Text("Option A — Official LibreLink / Lingo App")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)
                .textCase(.uppercase)

            stepRow(number: 1, text: "Install the FreeStyle LibreLink app (Libre 3) or the Abbott Lingo app from the App Store and complete sensor setup")
            stepRow(number: 2, text: "In the app, go to Settings → Connected Apps → Apple Health and tap Connect")
            stepRow(number: 3, text: "On the Health permissions screen, enable Blood Glucose and tap Allow")
            stepRow(number: 4, text: "Open Diabetes Feast and grant HealthKit permission when prompted")
            stepRow(number: 5, text: "Glucose readings will begin appearing once the app completes its next Health sync — this can take up to 3 hours")

            HStack(spacing: 10) {
                actionButton(
                    label: "Get LibreLink",
                    icon: "arrow.down.app.fill",
                    color: .teal
                ) {
                    openURL(URL(string: "https://apps.apple.com/us/app/freestyle-librelink-us/id1292816380")!)
                }

                actionButton(
                    label: "Open Health",
                    icon: "heart.fill",
                    color: .pink
                ) {
                    if let url = URL(string: "x-apple-health://") {
                        openURL(url)
                    }
                }
            }

            Divider()

            Text("Option B — Zukka (LibreLinkUp Follower)")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)
                .textCase(.uppercase)

            stepRow(number: 1, text: "Install Zukka from the App Store")
            stepRow(number: 2, text: "In the LibreLinkUp app (or on libreview.com), invite yourself as a Follower of your own Libre 3 account, then accept that invite")
            stepRow(number: 3, text: "In Zukka, choose the LibreLinkUp follower option and sign in with your Follower account credentials")
            stepRow(number: 4, text: "In Zukka settings, confirm Apple Health writing is enabled")
            stepRow(number: 5, text: "Return here and tap Sync on the Glucose tab — readings typically appear within 5–20 minutes of each scan")

            actionButton(
                label: "Get Zukka",
                icon: "arrow.down.app.fill",
                color: .blue
            ) {
                openURL(URL(string: "https://apps.apple.com/us/app/zukka/id6743448282")!)
            }

            infoBox(
                icon: "exclamationmark.triangle",
                color: .orange,
                text: "Zukka's Libre 3 support pulls data from Abbott's LibreLinkUp cloud service, not a direct Bluetooth connection. Expect roughly 5–20 minutes of lag end-to-end — much faster than the official app's batch sync, but not true real-time like Dexcom G7 over Bluetooth. This fits how Diabetes Feast is meant to be used: reviewing patterns over time rather than watching moment-to-moment numbers. If you want to see live changes, the LibreLink app running alongside Zukka still shows real-time readings. For tighter post-meal pattern review, consider supplementing with manual entries."
            )
        }
    }

    // MARK: - Reusable sub-views

    private func stepRow(number: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color.blue.opacity(0.12))
                    .frame(width: 22, height: 22)
                Text("\(number)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.blue)
            }
            // `text` is a String parameter, passed a different literal at
            // each call site — wrapping here (once) makes every call site
            // localizable without touching them individually.
            Text(LocalizedStringKey(text))
                .font(.subheadline)
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func infoBox(icon: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundColor(color)
                .frame(width: 18)
                .padding(.top, 1)
            Text(LocalizedStringKey(text))
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(color.opacity(0.07))
        .cornerRadius(8)
    }

    private func actionButton(label: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption)
                Text(LocalizedStringKey(label))
                    .font(.caption)
                    .fontWeight(.medium)
            }
            .foregroundColor(color)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(color.opacity(0.1))
            .cornerRadius(8)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Preview

#Preview {
    CGMSetupView()
}
