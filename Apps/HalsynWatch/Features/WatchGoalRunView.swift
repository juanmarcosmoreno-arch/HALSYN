import HalsynCore
import HalsynDesign
import SwiftUI

/// Carrera libre con objetivo: distancia (el anillo dice cuánto falta) y/o
/// ritmo (el anillo se pone rojo si vas más lento, verde en ritmo). Recuerda
/// la última elección.
struct WatchGoalRunView: View {
    @Environment(WorkoutManager.self) private var workout
    @AppStorage("halsyn.watch.goalDistance") private var distance: Double = 5000
    @AppStorage("halsyn.watch.goalUsesPace") private var usesPace = false
    /// Segundos por kilómetro.
    @AppStorage("halsyn.watch.goalPace") private var paceSeconds: Double = 330

    private var unitSystem: UnitSystem { RunSettingsStore.shared.settings.unitSystem }
    /// De 1 a 10 km de medio en medio; después, las distancias habituales. Cualquier otra,
    /// con «Otra distancia» (corona, de a 0,1).
    static let distances: [Double] = [0] + stride(from: 1000.0, through: 10_000, by: 500).map { $0 } + [12_000, 15_000, 21_097.5, 30_000, 42_195]

    /// Las de la lista y, si elegiste otra, también esa (para que el selector la muestre).
    private var distanceOptions: [Double] {
        Self.distances.contains(distance) ? Self.distances : (Self.distances + [distance]).sorted()
    }

    /// Ritmos de 3:00 a 9:00 por unidad, de 5 en 5 segundos, guardados en s/km.
    private var paceOptions: [Double] {
        let perUnit = unitSystem.metersPerDistanceUnit / 1000
        return stride(from: 180.0, through: 540.0, by: 5).map { ($0 / perUnit).rounded() }
    }

    private var plan: IntervalPlan? {
        IntervalPlan.goalRun(
            distance: distance,
            pace: usesPace ? Pace(secondsPerKilometer: paceSeconds) : nil,
            name: String(localized: "Carrera con objetivo")
        )
    }

    var body: some View {
        List {
            Picker("Distancia", selection: $distance) {
                ForEach(distanceOptions, id: \.self) { meters in
                    Text(verbatim: distanceTitle(meters)).tag(meters)
                }
            }
            NavigationLink {
                GoalDistanceEditor(meters: $distance, unit: unitSystem)
            } label: {
                Label("Otra distancia", systemImage: "digitalcrown.arrow.clockwise")
            }
            Toggle("Ritmo objetivo", isOn: $usesPace)
            if usesPace {
                Picker("Ritmo", selection: Binding(get: { nearestPace }, set: { paceSeconds = $0 })) {
                    ForEach(paceOptions, id: \.self) { seconds in
                        Text(verbatim: "\(Pace(secondsPerKilometer: seconds).formatted(in: unitSystem)) \(unitSystem.paceUnitSymbol)").tag(seconds)
                    }
                }
            }
            Section {
                Button {
                    if let plan { Task { await workout.start(indoor: false, plan: plan) } }
                } label: {
                    Label("Empezar", systemImage: "figure.run")
                }
                .disabled(plan == nil)
                .listRowBackground(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(HalsynPalette.darkPrimary)))
                Button {
                    if let plan { Task { await workout.start(indoor: true, plan: plan) } }
                } label: {
                    Label("En cinta", systemImage: "figure.run.treadmill")
                }
                .disabled(plan == nil)
            } footer: {
                Text(plan == nil
                     ? LocalizedStringKey("Elige una distancia, un ritmo o los dos.")
                     : LocalizedStringKey("El anillo marca lo que falta. Con ritmo: verde si vas en ritmo, rojo si vas más lento y amarillo si vas más rápido (± 5 s)."))
            }
        }
        .navigationTitle("Con objetivo")
    }

    private var nearestPace: Double {
        paceOptions.min { abs($0 - paceSeconds) < abs($1 - paceSeconds) } ?? paceSeconds
    }

    private func distanceTitle(_ meters: Double) -> String {
        switch meters {
        case 0: String(localized: "Sin distancia")
        case 21_097.5: String(localized: "Media maratón")
        case 42_195: String(localized: "Maratón")
        default:
            // 3,5 km en lugar de 3,50 km.
            if meters >= 1000, abs(meters / 100 - (meters / 100).rounded()) < 0.01, abs(meters / 1000 - (meters / 1000).rounded()) > 0.001 {
                HalsynFormat.decimal(meters / 1000, fractionDigits: 1) + " km"  // nolocalize
            } else {
                IntervalPlanFormatter.goal(.distance(meters), unit: .metric)
            }
        }
    }
}

/// Distancia a medida con la corona, de 0,1 en 0,1 (km o mi, según las unidades).
private struct GoalDistanceEditor: View {
    @Binding var meters: Double
    let unit: UnitSystem
    @Environment(\.dismiss) private var dismiss
    @State private var value: Double = 5
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: HalsynFormat.decimal(value, fractionDigits: 1))
                    .font(.system(size: 44, weight: .semibold, design: .rounded).monospacedDigit())
                Text(verbatim: unit.distanceUnitSymbol)
                    .font(.headline)
                    .foregroundStyle(Color(HalsynPalette.darkAccent))
            }
            .focusable()
            .focused($focused)
            .digitalCrownRotation($value, from: 0.1, through: 100, by: 0.1, sensitivity: .medium, isContinuous: false, isHapticFeedbackEnabled: true)
            HStack {
                Button { value = max(0.1, ((value - 0.1) * 10).rounded() / 10) } label: { Image(systemName: "minus") }
                Button { value = min(100, ((value + 0.1) * 10).rounded() / 10) } label: { Image(systemName: "plus") }
            }
            Button("Listo") {
                meters = ((value * 10).rounded() / 10) * unit.metersPerDistanceUnit
                dismiss()
            }
            .tint(Color(HalsynPalette.darkAccent))
            Text("Gira la corona para cambiarla.")
                .font(.caption2)
                .foregroundStyle(Color(HalsynPalette.secondaryTextDark))
        }
        .navigationTitle("Distancia")
        .onAppear {
            let current = meters > 0 ? meters / unit.metersPerDistanceUnit : 5
            value = (current * 10).rounded() / 10
            focused = true
        }
    }
}
