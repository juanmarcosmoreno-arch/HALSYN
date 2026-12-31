import Charts
import HalsynCore
import HalsynDesign
import Observation
import SwiftUI

/// Plan de entrenamiento guardado en este iPhone.
@MainActor
@Observable
final class TrainingPlanStore {
    static let shared = TrainingPlanStore()
    static let key = "halsyn.trainingPlan"
    /// Id del plan de intervalos que se envía al reloj con la sesión del día.
    static let watchPlanID = "halsyn-plan-today"

    private(set) var plan: TrainingPlan?
    /// Ajustes automáticos de los próximos días (molestias, fatiga, seguridad).
    private(set) var advice: PlanAdvice?
    static let rejectedAdviceKey = "halsyn.plan.rejectedAdvice"
    @ObservationIgnored private let defaults: UserDefaults

    /// El plan que se muestra y se manda al reloj: con los ajustes, salvo que
    /// los hayas rechazado. El plan guardado no cambia.
    var displayPlan: TrainingPlan? {
        guard let plan else { return nil }
        guard let advice, !advice.isEmpty, !isRejected(advice) else { return plan }
        return PlanAdvisor.apply(advice, to: plan)
    }

    func isRejected(_ advice: PlanAdvice) -> Bool {
        defaults.string(forKey: Self.rejectedAdviceKey) == advice.signature
    }

    func setRejected(_ rejected: Bool) {
        if rejected, let advice {
            defaults.set(advice.signature, forKey: Self.rejectedAdviceKey)
        } else {
            defaults.removeObject(forKey: Self.rejectedAdviceKey)
        }
        // Fuerza el refresco de las vistas que leen `displayPlan`.
        let current = advice
        advice = nil
        advice = current
        syncToWatch()
    }

    @ObservationIgnored private var adviceInputs: (recovery: [RecoveryEstimate], runs: [WorkoutSummary])?

    /// Al registrar o resolver una molestia: recalcula con los últimos datos.
    func refreshAdvice() {
        guard let adviceInputs else { return }
        updateAdvice(recovery: adviceInputs.recovery, runs: adviceInputs.runs)
    }

    /// Recalcula los ajustes con la recuperación, las carreras y las molestias.
    func updateAdvice(recovery: [RecoveryEstimate], runs: [WorkoutSummary]) {
        adviceInputs = (recovery, runs)
        guard let plan else {
            advice = nil
            return
        }
        advice = PlanAdvisor.advise(
            plan: plan,
            today: .now,
            calendar: .current,
            recovery: recovery.map { (day: $0.day, value: $0.value) },
            runs: runs,
            maxHeartRate: FitnessStore.shared.maxHeartRate(for: runs).value,
            complaints: ComplaintStore.shared.complaints,
            healthEvents: HealthEventStore.shared.events,
            physiologicalLowDays: Set(recovery.filter { estimate in
                estimate.components.contains { ($0.kind == .heartRateVariability || $0.kind == .restingHeartRate) && $0.impact == .negative }
            }.map { Calendar.current.startOfDay(for: $0.day) })
        )
        syncToWatch()
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        plan = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(TrainingPlan.self, from: $0) }
    }

    func save(_ plan: TrainingPlan?) {
        self.plan = plan
        if let plan, let data = try? JSONEncoder().encode(plan) {
            defaults.set(data, forKey: Self.key)
        } else {
            defaults.removeObject(forKey: Self.key)
            RunSettingsStore.shared.update { settings in settings.intervalPlans.removeAll { $0.id == Self.watchPlanID } }
        }
        syncToWatch()
    }

    /// Sesión de hoy adaptada a la recuperación (la que se ve en la tarjeta) y
    /// la del plan de la que salió: si el plan cambia, la adaptación deja de valer.
    @ObservationIgnored private var adaptation: (original: PlannedSession, adapted: PlannedSession)?

    /// El objetivo y los próximos días del plan, en el reloj (SPRING › Plan).
    /// Solo se envía si cambió, para no despertar al reloj cada vez.
    func syncToWatch(original: PlannedSession? = nil, adapted: PlannedSession? = nil) {
        if let original, let adapted { adaptation = (original, adapted) }
        let calendar = Calendar.current
        let shown = displayPlan
        let current = shown?.session(on: .now, calendar: calendar)
        let today = adaptation.flatMap { $0.original == current ? $0.adapted : nil }
        let snapshot = shown.map { PlanSnapshot(plan: $0, today: .now, adaptedToday: today, calendar: calendar) }
        guard RunSettingsStore.shared.settings.planSnapshot != snapshot else { return }
        RunSettingsStore.shared.update { $0.planSnapshot = snapshot }
    }

    /// Plan nuevo en lugar del actual: la sesión del día que se había enviado al
    /// reloj era del plan anterior y se quita.
    func replace(with plan: TrainingPlan) {
        RunSettingsStore.shared.update { settings in settings.intervalPlans.removeAll { $0.id == Self.watchPlanID } }
        save(plan)
    }

    /// Cambio a mano en la semana actual. Si cambia la sesión de hoy, la que se
    /// había enviado al reloj ya no vale y se quita. Devuelve si se aplicó.
    @discardableResult
    func edit(_ change: (TrainingPlan) -> TrainingPlan?) -> Bool {
        guard let plan, let updated = change(plan) else { return false }
        let calendar = Calendar.current
        if plan.session(on: .now, calendar: calendar) != updated.session(on: .now, calendar: calendar) {
            RunSettingsStore.shared.update { settings in settings.intervalPlans.removeAll { $0.id == Self.watchPlanID } }
        }
        save(updated)
        return true
    }

    /// Reajuste semanal automático (una vez por semana).
    func replanIfNeeded(runs: [WorkoutSummary]) {
        // Con datos de demostración no se reajusta: el plan es del usuario real.
        guard let plan, !runs.contains(where: \.origin.isDemo),
              TrainingPlanGenerator.needsWeeklyReplan(plan, today: .now, calendar: .current) else { return }
        save(TrainingPlanGenerator.replan(plan, runs: runs, estimate: FitnessStore.shared.estimate(runs: runs), today: .now, calendar: .current))
    }

    /// Tras registrar o borrar un resultado: ritmos y semanas con la forma nueva.
    func applyLatestFitness(runs: [WorkoutSummary]) {
        guard let plan, !runs.contains(where: \.origin.isDemo) else { return }
        save(TrainingPlanGenerator.replan(plan, runs: runs, estimate: FitnessStore.shared.estimate(runs: runs), updatingFitness: true, today: .now, calendar: .current))
    }

    /// Pone la sesión en el reloj (SPRING › Intervalos), sustituyendo la anterior del plan.
    func sendToWatch(_ session: PlannedSession) -> Bool {
        let name = String(localized: String.LocalizationValue(session.kind.title))
        guard let watchPlan = PlanAdaptation.intervalPlan(for: session, id: Self.watchPlanID, name: name) else { return false }
        RunSettingsStore.shared.update { settings in
            settings.intervalPlans.removeAll { $0.id == Self.watchPlanID }
            settings.intervalPlans.insert(watchPlan, at: 0)
        }
        return true
    }
}

// MARK: - Tarjeta de SPRING

struct TrainingPlanCard: View {
    let workouts: [WorkoutSummary]
    @Environment(AppModel.self) private var model
    @AppStorage(AppPreferences.unitSystemKey) private var unitSystem: UnitSystem = .metric
    @State private var guidance: TrainingGuidance = .unknown
    @State private var showsSetup = false
    @State private var confirmingDiscard = false
    @State private var testResult: PerformanceResult?
    @State private var editingToday = false
    @State private var editingGoal = false
    @State private var editingDay: PlanDay?
    @State private var linkingSession: PlannedSession?
    private var store: TrainingPlanStore { .shared }

    var body: some View {
        HalsynCard {
            VStack(alignment: .leading, spacing: HalsynSpacing.m) {
                HalsynSectionHeader("Plan de entrenamiento", eyebrow: HalsynModule.mal.brandName)
                if let plan = store.displayPlan {
                    planContent(plan)
                } else {
                    ExpandableText("Elige una carrera y una fecha: HÅLSYN arma tus semanas a partir de tus carreras recientes y adapta la sesión de cada día a tu recuperación.")
                        .font(.halsynBody)
                        .foregroundStyle(.halsynSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    HalsynPrimaryButton("Crear plan", systemImage: "calendar.badge.plus") {
                        showsSetup = true
                    }
                }
            }
        }
        .sheet(isPresented: $showsSetup) {
            PlanSetupView(workouts: workouts)
        }
        .sheet(item: $testResult) { prefill in
            ResultEntryView(prefill: prefill) { result in
                FitnessStore.shared.add(result)
                store.applyLatestFitness(runs: workouts)
            }
        }
        .sheet(isPresented: $editingToday) {
            PlanSessionEditView(day: .now)
        }
        .sheet(isPresented: $editingGoal) {
            PlanSetupView(workouts: workouts, editing: store.plan?.goal)
        }
        .sheet(item: $editingDay) { day in
            PlanSessionEditView(day: day.date)
        }
        .sheet(item: $linkingSession) { session in
            PlanSessionLinkView(session: session, runs: workouts)
        }
        .task(id: "\(model.reloadKey)|\(workouts.count)") {
            store.replanIfNeeded(runs: workouts)
            // Un valor por día para ver cómo cambia la probabilidad.
            if !model.isDemo, let plan = store.plan,
               let probability = GoalProbability.evaluateInApp(plan: plan, performance: FitnessStore.shared.performance(runs: workouts), runs: workouts, today: .now, calendar: .current) {
                GoalProbabilityHistory.record(probability, goal: plan.goal)
            }
            let today = Date.now
            let recoveryHistory = await model.provider.recoveryEstimates(endingOn: today, days: 28)
            if !model.isDemo {
                store.updateAdvice(recovery: recoveryHistory, runs: workouts)
            }
            let recovery = recoveryHistory.last { Calendar.current.isDateInToday($0.day) }?.value
            let signals = await model.provider.unusualSignals(on: today, calendar: .current)
            guidance = ReadinessEngine.guidance(recovery: recovery, signals: signals)
            // El reloj recibe el plan con la sesión de hoy ya adaptada (con datos reales).
            if !model.isDemo, let plan = store.displayPlan, let planned = plan.session(on: today, calendar: .current) {
                store.syncToWatch(original: planned, adapted: PlanAdaptation.adapt(planned, guidance: guidance, paces: plan.paces).session)
            } else {
                store.syncToWatch()
            }
        }
    }

    @ViewBuilder
    private func planContent(_ plan: TrainingPlan) -> some View {
        let calendar = Calendar.current
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: .now), to: calendar.startOfDay(for: plan.goal.raceDate)).day ?? 0
        HStack(alignment: .firstTextBaseline) {
            Text(LocalizedStringKey(plan.goal.distance.title))
                .font(.halsynHeadline)
            if let goal = plan.goal.goalTime {
                Text(verbatim: HalsynFormat.duration(goal))
                    .font(.halsynHeadline.monospacedDigit())
                    .foregroundStyle(.halsynAccentText)
            }
            Spacer()
            if days >= 0 {
                Text("Faltan \(days) días")
                    .font(.halsynCaption)
                    .foregroundStyle(.halsynSecondaryText)
            }
        }
        let estimate = FitnessStore.shared.estimate(runs: workouts)
        if days >= 0 {
            if let probability = GoalProbability.evaluateInApp(plan: plan, performance: FitnessStore.shared.performance(runs: workouts), runs: workouts, today: .now, calendar: calendar) {
                GoalProbabilitySummary(probability: probability, goal: plan.goal)
            } else {
                GoalProbabilityMissing(hasGoalTime: plan.goal.goalTime != nil) { editingGoal = true }
            }
        }
        let progress = PlanProgress.evaluate(plan: plan, runs: workouts, estimate: estimate, today: .now, calendar: calendar)
        if progress.status != .notStarted {
            let done = SessionText.distance(progress.actualDistance, unit: unitSystem)
            let planned = SessionText.distance(progress.plannedDistance, unit: unitSystem)
            HalsynStatusIndicator(RaceGoalText.progressStatus(progress.status), text: String(localized: "\(done) de \(planned) planeados en las últimas semanas"))
        }
        if let week = plan.week(containing: .now, calendar: calendar) {
            Text("Semana \(week.index + 1) de \(plan.weeks.count) · \(String(localized: String.LocalizationValue(week.phase.title)))")
                .font(.halsynCaption)
                .foregroundStyle(.halsynSecondaryText)
        }
        if let advice = store.advice, !advice.isEmpty {
            PlanAdviceView(advice: advice)
        }
        ComplaintRow()
        if let planned = plan.session(on: .now, calendar: calendar) {
            let adapted = PlanAdaptation.adapt(planned, guidance: guidance, paces: plan.paces)
            todaySession(adapted.session, original: planned, change: adapted.change)
        } else if plan.goal.gymWeekdays?.contains(calendar.component(.weekday, from: .now)) == true {
            Label("Hoy no hay carrera: día de gimnasio.", systemImage: "dumbbell")
                .font(.halsynBody)
                .foregroundStyle(.halsynSecondaryText)
            NavigationLink {
                RunnerStrengthView()
            } label: {
                Label("Ejercicios de fuerza para corredores", systemImage: "figure.strengthtraining.functional")
                    .font(.halsynCaption)
            }
        } else {
            Label("Hoy no hay sesión: descanso.", systemImage: "bed.double")
                .font(.halsynBody)
                .foregroundStyle(.halsynSecondaryText)
        }
        if plan.canEdit(.now, today: .now, calendar: calendar) {
            Button {
                editingToday = true
            } label: {
                Label(editTodayTitle(plan), systemImage: "arrow.left.arrow.right")
                    .font(.halsynCaption)
            }
        }
        if let week = plan.week(containing: .now, calendar: calendar) {
            weekChecklist(week, plan: plan)
        }
        NavigationLink {
            TrainingPlanView()
        } label: {
            Label("Ver todas las semanas", systemImage: "calendar")
                .font(.halsynCaption)
        }
        Button {
            editingGoal = true
        } label: {
            Label("Cambiar objetivo o fecha", systemImage: "flag.checkered")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .font(.halsynCaption)
        HStack(spacing: HalsynSpacing.s) {
            Button {
                // La pantalla de creación avisa de que reemplaza el plan actual.
                showsSetup = true
            } label: {
                Label("Nuevo plan", systemImage: "calendar.badge.plus")
                    .frame(maxWidth: .infinity)
            }
            Button(role: .destructive) {
                confirmingDiscard = true
            } label: {
                Label("Descartar", systemImage: "trash")
                    .frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.bordered)
        .font(.halsynCaption)
        .confirmationDialog("¿Descartar el plan?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Descartar el plan", role: .destructive) { store.save(nil) }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Se borran las semanas del plan y la sesión del día enviada al reloj. Tus carreras y tus resultados de tests se conservan.")
        }
    }

    /// Las sesiones de esta semana, con las hechas marcadas. Tocar un día de
    /// hoy en adelante lo abre para cambiarlo.
    private func weekChecklist(_ week: PlannedWeek, plan: TrainingPlan) -> some View {
        let count = week.completion(runs: workouts, today: .now, calendar: .current)
        return VStack(alignment: .leading, spacing: HalsynSpacing.s) {
            Divider().overlay(Color.halsynHairline)
            HStack {
                Text("Esta semana")
                    .font(.halsynHeadline)
                Spacer()
                Text("\(count.done) de \(count.planned) hechas")
                    .font(.halsynCaption.monospacedDigit())
                    .foregroundStyle(count.done == count.planned && count.planned > 0 ? Color.halsynPositive : Color.halsynSecondaryText)
            }
            ForEach(week.sessions) { session in
                let status = SessionCompletion.evaluate(session, runs: workouts, today: .now, calendar: .current)
                let editable = plan.canEdit(session.date, today: .now, calendar: .current)
                Button {
                    // De hoy en adelante se cambia la sesión; las pasadas se marcan como hechas otro día.
                    if editable { editingDay = PlanDay(date: session.date) } else { linkingSession = session }
                } label: {
                    PlanSessionRow(session: session, status: status, unitSystem: unitSystem)
                }
                .buttonStyle(.plain)
                .disabled(!editable && session.kind == .rest)
            }
        }
    }

    private func editTodayTitle(_ plan: TrainingPlan) -> LocalizedStringKey {
        if let session = plan.session(on: .now, calendar: .current), session.kind != .rest {
            return "Cambiar la sesión de hoy"
        }
        return "Correr hoy (traer una sesión)"
    }

    private func todaySession(_ session: PlannedSession, original: PlannedSession, change: PlanAdaptation.Change) -> some View {
        VStack(alignment: .leading, spacing: HalsynSpacing.s) {
            HStack(spacing: HalsynSpacing.s) {
                Image(systemName: session.kind.systemImage)
                    .foregroundStyle(session.kind.isHard ? Color.halsynHighlight : Color.halsynAccentText)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Hoy: \(String(localized: String.LocalizationValue(session.kind.title)))")
                        .font(.halsynHeadline)
                        .foregroundStyle(.halsynPrimaryText)
                    Text(verbatim: SessionText.detail(session, unit: unitSystem))
                        .font(.halsynCaption)
                        .foregroundStyle(.halsynSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            switch change {
            case .softened:
                HalsynStatusIndicator(.caution, text: "Ajustada: tu recuperación de hoy es baja, así que cambiamos la sesión dura por una suave.")
            case .rested:
                HalsynStatusIndicator(.caution, text: "Ajustada: varias señales están fuera de tu rango. Hoy toca descansar.")
            case .none:
                EmptyView()
            }
            ExpandableText(LocalizedStringKey(session.kind.explanation))
                .font(.caption2)
                .foregroundStyle(.halsynSecondaryText)
            if session.kind != .rest {
                Label("Ya está en el reloj: SPRING › Plan. Empieza desde ahí.", systemImage: "applewatch")
                    .font(.caption2)
                    .foregroundStyle(.halsynSecondaryText)
            }
            if session.kind != .rest {
                TreadmillGuideView(session: session, easyPace: store.displayPlan?.paces.easy, unitSystem: unitSystem)
            }
            if session.kind == .test {
                let found = GoalCoach.testCandidate(for: original, runs: workouts, calendar: .current)
                Button {
                    testResult = found.map(PerformanceResult.init(testWorkout:))
                        ?? PerformanceResult(date: .now, distance: original.repeatDistance ?? 5000, time: 25 * 60, kind: .test)
                } label: {
                    Label(found == nil ? LocalizedStringKey("Registrar el resultado del test") : LocalizedStringKey("Guardar el test que corriste hoy"), systemImage: "stopwatch")
                }
                .buttonStyle(.borderedProminent)
                .tint(.halsynAccent)
                Text("Con el resultado se recalculan tu forma, tus ritmos y si el objetivo es alcanzable.")
                    .font(.caption2)
                    .foregroundStyle(.halsynSecondaryText)
            }
        }
    }
}

/// La sesión de hoy hecha en la cinta: velocidad e inclinación equivalentes.
struct TreadmillGuideView: View {
    let session: PlannedSession
    let easyPace: PaceRange?
    let unitSystem: UnitSystem
    @AppStorage(TreadmillText.inclineKey) private var incline = TreadmillEquivalent.referenceIncline

    var body: some View {
        let steps = TreadmillEquivalent.guide(for: session, easyPace: easyPace, incline: incline)
        if !steps.isEmpty {
            CollapsibleDetails("¿No puedes salir? Hazla en cinta") {
                VStack(alignment: .leading, spacing: HalsynSpacing.s) {
                    Picker("Inclinación", selection: $incline) {
                        ForEach(TreadmillEquivalent.inclines, id: \.self) { value in
                            Text(verbatim: TreadmillText.percent(value)).tag(value)
                        }
                    }
                    .pickerStyle(.segmented)
                    ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                        Label {
                            Text(verbatim: TreadmillText.line(step, unit: unitSystem))
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "figure.run.treadmill")
                                .foregroundStyle(.halsynAccentText)
                        }
                        .font(.halsynCaption)
                    }
                    Text("En el reloj elige «Empezar en cinta»: durante la sesión te muestra la velocidad a poner en lugar del ritmo.")
                        .font(.caption2)
                        .foregroundStyle(.halsynSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(LocalizedStringKey(TreadmillText.explanation))
                        .font(.caption2)
                        .foregroundStyle(.halsynSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: - Crear plan

struct PlanSetupView: View {
    let workouts: [WorkoutSummary]
    /// Objetivo del plan actual: se cambia objetivo, fecha o semana y se rehace el plan.
    var editing: PlanGoal?
    @State private var prefilled = false
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AppPreferences.unitSystemKey) private var unitSystem: UnitSystem = .metric
    @State private var distance: RaceDistance = .tenK
    @State private var raceDate = Calendar.current.date(byAdding: .weekOfYear, value: 10, to: .now) ?? .now
    @State private var runsPerWeek = 4
    @State private var longRunWeekday = 1
    @State private var gymWeekdays: Set<Int> = []
    @State private var hasGoalTime = false
    @State private var goalTime: TimeInterval = 50 * 60
    @State private var enteringResult = false
    @State private var testSent = false
    @State private var testPrefill: PerformanceResult?
    private var fitness: FitnessStore { .shared }

    private var minimumDate: Date { Calendar.current.date(byAdding: .day, value: 7 * TrainingPlanGenerator.minimumWeeks, to: .now) ?? .now }
    private var maximumDate: Date { Calendar.current.date(byAdding: .day, value: 7 * TrainingPlanGenerator.maximumWeeks - 1, to: .now) ?? .now }
    private var weeklyDistance: Double { TrainingPlanGenerator.recentWeeklyDistance(workouts, endingOn: .now, calendar: .current) }

    var body: some View {
        let estimate = fitness.estimate(runs: workouts)
        NavigationStack {
            Form {
                Section {
                    Picker("Distancia", selection: $distance) {
                        ForEach(RaceDistance.allCases) { Text(LocalizedStringKey($0.title)).tag($0) }
                    }
                    DatePicker("Fecha de la carrera", selection: $raceDate, in: minimumDate...maximumDate, displayedComponents: .date)
                    Toggle("Tengo un tiempo objetivo", isOn: $hasGoalTime)
                    if hasGoalTime {
                        DurationPicker(seconds: $goalTime)
                    }
                }

                fitnessSection(estimate)

                if let estimate {
                    assessmentSection(estimate)
                }

                Section {
                    Stepper(value: $runsPerWeek, in: 3...5) {
                        LabeledContent("Días de carrera por semana", value: "\(runsPerWeek)")
                    }
                    Picker("Día de la tirada larga", selection: $longRunWeekday) {
                        ForEach([7, 1], id: \.self) { weekday in
                            Text(Calendar.current.weekdaySymbols[weekday - 1].capitalized).tag(weekday)
                        }
                    }
                } header: {
                    Text("Tu semana")
                }

                Section {
                    GymWeekdayPicker(selection: $gymWeekdays)
                    NavigationLink("Ejercicios de fuerza para corredores") {
                        RunnerStrengthView()
                    }
                } header: {
                    Text("Días de gimnasio")
                } footer: {
                    ExpandableText("Las series y el umbral se ponen lejos del gimnasio: ni el mismo día ni el siguiente, que las piernas también se cansan con la fuerza.")
                }

                if editing != nil {
                    Section {
                    } footer: {
                        ExpandableText("El plan se rehace desde hoy con lo nuevo: semanas, volumen y ritmos. Los cambios a mano de esta semana se pierden; tus carreras y tus resultados de tests se conservan.")
                            .foregroundStyle(.halsynCaution)
                    }
                } else if TrainingPlanStore.shared.plan != nil {
                    Section {
                    } footer: {
                        Text("El plan actual se reemplaza cuando crees el nuevo. Tus carreras y tus resultados de tests se conservan.")
                            .foregroundStyle(.halsynCaution)
                    }
                }

                Section {
                } footer: {
                    ExpandableText("Partimos de tu volumen de las últimas 4 semanas y lo subimos poco a poco, con una semana más suave cada cuatro. Cada sesión tiene una distancia mínima, así que si corres poco, las primeras semanas pueden sumar algo más que tu media. Cada semana el plan se reajusta con lo que corriste de verdad, y cada 6 semanas hay un test para actualizar tus ritmos.")
                }
            }
            .navigationTitle(editing == nil ? LocalizedStringKey("Nuevo plan") : LocalizedStringKey("Cambiar objetivo"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(editing == nil ? LocalizedStringKey("Crear") : LocalizedStringKey("Guardar")) {
                        guard let estimate else { return }
                        let goal = PlanGoal(distance: distance, raceDate: raceDate, runsPerWeek: runsPerWeek, longRunWeekday: longRunWeekday, gymWeekdays: gymWeekdays, goalTime: hasGoalTime && goalTime > 0 ? goalTime : nil)
                        if let plan = TrainingPlanGenerator.make(goal: goal, estimate: estimate, weeklyDistance: weeklyDistance, today: .now, calendar: .current) {
                            // Si desde aquí se envió el test al reloj, se conserva (ya
                            // sustituyó a la sesión del plan anterior).
                            if testSent {
                                TrainingPlanStore.shared.save(plan)
                            } else {
                                TrainingPlanStore.shared.replace(with: plan)
                            }
                            dismiss()
                        }
                    }
                    .disabled(estimate == nil)
                }
            }
            .sheet(isPresented: $enteringResult) {
                ResultEntryView { result in
                    FitnessStore.shared.add(result)
                }
            }
            .sheet(item: $testPrefill) { prefill in
                ResultEntryView(prefill: prefill) { result in
                    FitnessStore.shared.add(result)
                }
            }
            .onAppear {
                if let editing, !prefilled {
                    prefilled = true
                    distance = editing.distance
                    raceDate = min(max(editing.raceDate, minimumDate), maximumDate)
                    runsPerWeek = editing.runsPerWeek
                    longRunWeekday = editing.longRunWeekday
                    gymWeekdays = editing.gymWeekdays ?? []
                    hasGoalTime = editing.goalTime != nil
                    goalTime = editing.goalTime ?? goalTime
                }
                if !hasGoalTime { goalTime = VDOT.raceTime(vdot: estimate?.vdot ?? 40, distance: distance.rawValue).rounded() }
            }
            .onChange(of: distance) { _, newValue in
                // Al abrir para cambiar el objetivo se conserva el tiempo que tenía.
                if let editing, editing.distance == newValue, let kept = editing.goalTime, hasGoalTime {
                    goalTime = kept
                    return
                }
                goalTime = VDOT.raceTime(vdot: estimate?.vdot ?? 40, distance: newValue.rawValue).rounded()
            }
            .onChange(of: estimate?.vdot) { _, vdot in
                if let vdot, !hasGoalTime { goalTime = VDOT.raceTime(vdot: vdot, distance: distance.rawValue).rounded() }
            }
        }
    }

    @ViewBuilder
    private func fitnessSection(_ estimate: FitnessEstimate?) -> some View {
        Section {
            if let estimate {
                LabeledContent {
                    Text(verbatim: RaceGoalText.vdot(estimate.vdot)).monospacedDigit()
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Tu forma (VDOT)")
                        Text(verbatim: RaceGoalText.source(estimate, unit: unitSystem))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                ExpandableText("Para calcular tus ritmos y si el objetivo es posible, primero hace falta medir tu forma: un test a tope o una carrera reciente.")
                    .foregroundStyle(.secondary)
            }
            Button {
                enteringResult = true
            } label: {
                Label("Registrar un test o una carrera", systemImage: "plus.circle")
            }
            if estimate == nil || estimate?.needsTest(today: .now, calendar: .current) == true {
                let testDistance = TrainingPlanGenerator.testDistance(weeklyDistance: weeklyDistance)
                Button {
                    let session = PlannedSession(date: .now, kind: .test, distance: testDistance + 3000, repeats: 1, repeatDistance: testDistance)
                    testSent = TrainingPlanStore.shared.sendToWatch(session)
                } label: {
                    Label(testSent ? LocalizedStringKey("Test enviado al reloj") : LocalizedStringKey("Hacer el test con el reloj"), systemImage: testSent ? "checkmark.circle.fill" : "stopwatch")
                }
                if testSent {
                    let length = SessionText.distance(testDistance, unit: unitSystem)
                    ExpandableText("Calienta 10–15 min suave sin grabar y haz 3 o 4 aceleraciones. Luego inicia el test en el reloj y corre \(length) a tope, a ritmo parejo. Cuando el reloj diga «Intervalos completados», detén el entrenamiento enseguida.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                // Si ya corriste el test hoy, se guarda con un toque.
                let todayTest = PlannedSession(date: .now, kind: .test, distance: testDistance + 3000, repeats: 1, repeatDistance: testDistance)
                if let found = GoalCoach.testCandidate(for: todayTest, runs: workouts, calendar: .current),
                   !fitness.results.contains(where: { $0.workoutID == found.id }) {
                    Button {
                        testPrefill = PerformanceResult(testWorkout: found)
                    } label: {
                        Label("Guardar el test que corriste hoy", systemImage: "stopwatch")
                    }
                }
            }
        } header: {
            Text("Tu forma actual")
        } footer: {
            if estimate?.isFromTraining == true {
                ExpandableText("Estimada con tu mejor entrenamiento reciente: probablemente se queda corta. Si creas el plan así, la primera semana empieza con un test.")
            }
        }
    }

    private func assessmentSection(_ estimate: FitnessEstimate) -> some View {
        let assessment = GoalCoach.assess(goalTime: hasGoalTime ? goalTime : nil, distance: distance, raceDate: raceDate, estimate: estimate, weeklyDistance: weeklyDistance, today: .now, calendar: .current)
        return Section {
            if let verdict = assessment.verdict {
                HalsynStatusIndicator(RaceGoalText.verdictStatus(verdict), text: RaceGoalText.verdictTitle(verdict))
            }
            Text(RaceGoalText.verdictDetail(assessment))
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledContent("Con tu forma de hoy") {
                Text(verbatim: HalsynFormat.duration(assessment.predictedTime)).monospacedDigit()
            }
            LabeledContent("Con la mejora habitual hasta la carrera") {
                Text(verbatim: HalsynFormat.duration(assessment.reachableTime)).monospacedDigit()
            }
            ForEach(Array(assessment.warnings.enumerated()), id: \.offset) { _, warning in
                Label {
                    Text(RaceGoalText.warning(warning, weekly: weeklyDistance, unit: unitSystem))
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .font(.caption)
                .foregroundStyle(.halsynCaution)
            }
        } header: {
            Text("¿Es posible?")
        } footer: {
            ExpandableText("Mejora habitual: como mucho 1 punto de VDOT cada 4 a 6 semanas de entrenamiento constante (pauta de Daniels). Ambicioso es hasta el doble de rápido. La mejora real varía mucho entre personas.")
        }
    }
}

// MARK: - Todas las semanas

struct TrainingPlanView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppPreferences.unitSystemKey) private var unitSystem: UnitSystem = .metric
    @State private var confirmingDelete = false
    @State private var showsSetup = false
    @State private var runs: [WorkoutSummary]?
    @State private var editingDay: EditingDay?
    @State private var linkingSession: PlannedSession?
    @State private var editingGoal = false
    @Environment(\.dismiss) private var dismiss

    private struct EditingDay: Identifiable {
        let date: Date
        var id: Date { date }
    }
    private var store: TrainingPlanStore { .shared }

    var body: some View {
        HalsynScreen {
            if let plan = store.displayPlan {
                if let runs {
                    GoalStatusCard(plan: plan, runs: runs)
                } else {
                    HalsynLoadingState()
                }
                HalsynCard {
                    VStack(alignment: .leading, spacing: HalsynSpacing.s) {
                        HalsynSectionHeader("Tus ritmos", eyebrow: HalsynLexicon.fart.rawValue)
                        paceRow("Suave", plan.paces.easy)
                        paceRow("Umbral", plan.paces.tempo)
                        paceRow("Series", plan.paces.interval)
                        LabeledContent("Ritmo objetivo de carrera", value: "\(plan.paces.race.formatted(in: unitSystem)) \(unitSystem.paceUnitSymbol)")
                            .font(.halsynCaption)
                    }
                }
                WeeklyVolumeChart(plan: plan, unitSystem: unitSystem)
                ForEach(plan.weeks) { week in
                    weekCard(week)
                }
                Button("Descartar el plan", role: .destructive) { confirmingDelete = true }
                    .confirmationDialog("¿Descartar el plan?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                        Button("Descartar el plan", role: .destructive) {
                            store.save(nil)
                            dismiss()
                        }
                        Button("Cancelar", role: .cancel) {}
                    } message: {
                        Text("Se borran las semanas del plan y la sesión del día enviada al reloj. Tus carreras y tus resultados de tests se conservan.")
                    }
                ExpandableText("Pautas habituales de entrenamiento, no una prescripción. Si tienes dolor o una lesión, para y consulta a un profesional.")
                    .font(.caption2)
                    .foregroundStyle(.halsynSecondaryText)
            }
        }
        .navigationTitle("Plan de entrenamiento")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if store.plan != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            editingGoal = true
                        } label: {
                            Label("Cambiar objetivo o fecha", systemImage: "flag.checkered")
                        }
                        Button {
                            showsSetup = true
                        } label: {
                            Label("Nuevo plan", systemImage: "calendar.badge.plus")
                        }
                        Button(role: .destructive) {
                            confirmingDelete = true
                        } label: {
                            Label("Descartar el plan", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel(Text("Opciones del plan"))
                }
            }
        }
        .sheet(isPresented: $showsSetup) {
            PlanSetupView(workouts: runs ?? [])
        }
        .sheet(item: $editingDay) { day in
            PlanSessionEditView(day: day.date)
        }
        .sheet(item: $linkingSession) { session in
            PlanSessionLinkView(session: session, runs: runs ?? [])
        }
        .sheet(isPresented: $editingGoal) {
            PlanSetupView(workouts: runs ?? [], editing: store.plan?.goal)
        }
        .task(id: model.reloadKey) {
            // Limpias (sin duplicados) y con las sesiones marcadas como hechas otro día.
            runs = WorkoutQualityStore.shared.clean(await model.provider.recentWorkouts(limit: 120))
        }
    }

    private func paceRow(_ title: LocalizedStringKey, _ range: PaceRange) -> some View {
        LabeledContent {
            Text(verbatim: "\(range.formatted(in: unitSystem)) \(unitSystem.paceUnitSymbol)").monospacedDigit()
        } label: {
            Text(title)
        }
        .font(.halsynCaption)
    }

    private func weekCard(_ week: PlannedWeek) -> some View {
        let isCurrent = Calendar.current.dateInterval(of: .weekOfYear, for: .now)?.contains(week.start) ?? false
        return HalsynCard {
            VStack(alignment: .leading, spacing: HalsynSpacing.s) {
                HStack {
                    Text("Semana \(week.index + 1)")
                        .font(.halsynHeadline)
                    Text(LocalizedStringKey(week.phase.title))
                        .font(.halsynCaption)
                        .foregroundStyle(.halsynSecondaryText)
                    Spacer()
                    if week.start <= .now, let runs {
                        let count = week.completion(runs: runs, today: .now, calendar: .current)
                        Label {
                            Text(verbatim: "\(count.done)/\(count.planned)")
                        } icon: {
                            Image(systemName: "checkmark.circle")
                        }
                        .font(.halsynCaption.monospacedDigit())
                        .foregroundStyle(count.done == count.planned ? Color.halsynPositive : Color.halsynSecondaryText)
                    }
                    Text(verbatim: SessionText.distance(week.distance, unit: unitSystem))
                        .font(.halsynCaption.monospacedDigit())
                }
                if let gym = store.plan?.goal.gymWeekdays, !gym.isEmpty {
                    NavigationLink {
                        RunnerStrengthView()
                    } label: {
                        Label {
                            HStack(spacing: 4) {
                                Text(verbatim: GymWeekdayPicker.names(gym))
                                Image(systemName: "chevron.right")
                            }
                        } icon: {
                            Image(systemName: "dumbbell")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.halsynSecondaryText)
                }
                if isCurrent {
                    Text("Toca un día para moverlo, intercambiarlo, acortarlo o saltarlo.")
                        .font(.caption2)
                        .foregroundStyle(.halsynSecondaryText)
                }
                ForEach(week.sessions) { session in
                    let editable = store.plan?.canEdit(session.date, today: .now, calendar: .current) ?? false
                    Button {
                        if editable { editingDay = EditingDay(date: session.date) } else { linkingSession = session }
                    } label: {
                        sessionRow(session)
                    }
                    .buttonStyle(.plain)
                    .disabled(!editable && session.kind == .rest)
                }
            }
        }
        .overlay {
            if isCurrent {
                RoundedRectangle(cornerRadius: HalsynRadius.card, style: .continuous)
                    .strokeBorder(Color.halsynAccent, lineWidth: 2)
            }
        }
    }

    private func sessionRow(_ session: PlannedSession) -> some View {
        PlanSessionRow(session: session, status: SessionCompletion.evaluate(session, runs: runs ?? [], today: .now, calendar: .current), unitSystem: unitSystem)
    }
}

/// Una sesión del plan en una lista: día, tipo, detalle y si se hizo.
struct PlanSessionRow: View {
    let session: PlannedSession
    let status: SessionCompletion
    let unitSystem: UnitSystem

    var body: some View {
        HStack(alignment: .top, spacing: HalsynSpacing.s) {
            Text(session.date, format: .dateTime.weekday(.abbreviated))
                .font(.halsynCaption)
                .foregroundStyle(.halsynSecondaryText)
                .frame(width: 36, alignment: .leading)
            Image(systemName: session.kind.systemImage)
                .foregroundStyle(session.kind.isHard ? Color.halsynHighlight : Color.halsynAccentText)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(LocalizedStringKey(session.kind.title))
                    .font(.halsynCaption.weight(.semibold))
                    .strikethrough(status == .missed, color: .halsynSecondaryText)
                if session.kind != .rest {
                    Text(verbatim: SessionText.detail(session, unit: unitSystem))
                        .font(.caption2)
                        .foregroundStyle(.halsynSecondaryText)
                }
                if case let .partial(distance) = status {
                    Text("Hiciste \(SessionText.distance(distance, unit: unitSystem))")
                        .font(.caption2)
                        .foregroundStyle(.halsynCaution)
                }
                if status == .missed {
                    if let reason = SessionSkipStore.shared.reason(for: session.date) {
                        Label(SessionSkipText.title(reason), systemImage: SessionSkipText.systemImage(reason))
                            .font(.caption2)
                            .foregroundStyle(.halsynSecondaryText)
                    } else {
                        Text("Mantén pulsado para anotar por qué no la hiciste")
                            .font(.caption2)
                            .foregroundStyle(.halsynSecondaryText)
                    }
                }
            }
            Spacer(minLength: 0)
            SessionStatusIcon(status: status)
        }
        .contentShape(Rectangle())
        .contextMenu {
            if status == .missed {
                ForEach(SessionSkipReason.allCases, id: \.self) { reason in
                    Button {
                        SessionSkipStore.shared.set(reason, for: session.date)
                        TrainingPlanStore.shared.refreshAdvice()
                    } label: {
                        Label(SessionSkipText.title(reason), systemImage: SessionSkipText.systemImage(reason))
                    }
                }
                if SessionSkipStore.shared.reason(for: session.date) != nil {
                    Button("Quitar el motivo", systemImage: "xmark") {
                        SessionSkipStore.shared.set(nil, for: session.date)
                    }
                }
            }
        }
    }
}

/// ✓ hecha, ◐ parcial, ✕ no hecha, hoy o pendiente.
struct SessionStatusIcon: View {
    let status: SessionCompletion

    var body: some View {
        Group {
            switch status {
            case .done:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.halsynPositive)
            case .partial:
                Image(systemName: "circle.lefthalf.filled").foregroundStyle(.halsynCaution)
            case .missed:
                Image(systemName: "xmark.circle").foregroundStyle(.halsynSecondaryText)
            case .today:
                Text("Hoy")
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.halsynAccentSoft.opacity(0.6)))
                    .foregroundStyle(.halsynAccentText)
            case .upcoming:
                Image(systemName: "circle").foregroundStyle(.halsynHairline)
            case .rest:
                EmptyView()
            }
        }
        .font(.title3)
        .accessibilityLabel(Text(label))
    }

    private var label: LocalizedStringKey {
        switch status {
        case .done: "Hecha"
        case .partial: "Hecha en parte"
        case .missed: "No hecha"
        case .today: "Hoy"
        case .upcoming: "Pendiente"
        case .rest: "Descanso"
        }
    }
}

/// Volumen por semana: una barra por semana; la actual en color pleno y las de
/// asimilación y afinamiento más claras.
private struct WeeklyVolumeChart: View {
    let plan: TrainingPlan
    let unitSystem: UnitSystem

    var body: some View {
        let current = plan.week(containing: .now, calendar: .current)?.index
        HalsynCard {
            VStack(alignment: .leading, spacing: HalsynSpacing.s) {
                HalsynSectionHeader("Volumen por semana", eyebrow: HalsynLexicon.tid.rawValue)
                Chart(plan.weeks) { week in
                    BarMark(
                        x: .value("Semana", week.index + 1),
                        y: .value("Distancia", week.distance / unitSystem.metersPerDistanceUnit)
                    )
                    .cornerRadius(3)
                    .foregroundStyle(week.index == current ? Color.halsynHighlight : Color.halsynChart.opacity(week.phase == .recovery || week.phase == .taper ? 0.45 : 0.85))
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 6)) { AxisValueLabel() }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) {
                        AxisGridLine().foregroundStyle(Color.halsynHairline)
                        AxisValueLabel()
                    }
                }
                .frame(height: 150)
                .accessibilityLabel(Text("Volumen por semana"))
                Text(verbatim: unitSystem.distanceUnitSymbol)
                    .font(.caption2)
                    .foregroundStyle(.halsynSecondaryText)
            }
        }
    }
}

/// Días de la semana como fichas (lunes primero).
struct GymWeekdayPicker: View {
    @Binding var selection: Set<Int>

    /// 2 = lunes … 7 = sábado, 1 = domingo.
    static let order = [2, 3, 4, 5, 6, 7, 1]

    static func names(_ days: Set<Int>) -> String {
        order.filter(days.contains).map { Calendar.current.shortWeekdaySymbols[$0 - 1].capitalized }.formatted(.list(type: .and))
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Self.order, id: \.self) { weekday in
                let isOn = selection.contains(weekday)
                Button {
                    if isOn { selection.remove(weekday) } else { selection.insert(weekday) }
                } label: {
                    Text(verbatim: String(Calendar.current.veryShortWeekdaySymbols[weekday - 1]))
                        .font(.halsynCaption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .foregroundStyle(isOn ? Color.halsynSurface : Color.halsynPrimaryText)
                        .background(Circle().fill(isOn ? Color.halsynAccentText : Color.halsynHairline.opacity(0.6)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: Calendar.current.weekdaySymbols[weekday - 1]))
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
    }
}

/// Día del plan que se abre para editar.
struct PlanDay: Identifiable {
    let date: Date
    var id: Date { date }
}

/// Sesiones del plan hechas otro día: qué carrera cuenta para qué sesión (las que marcaste
/// a mano). Las que empezaste desde el reloj ya vienen marcadas en Salud.
@MainActor
@Observable
final class SessionLinkStore {
    static let shared = SessionLinkStore()
    static let key = "halsyn.plan.sessionLinks"

    /// Carrera → día de la sesión («aaaa-mm-dd»); vacío = cuenta para el día en que se corrió.
    private(set) var links: [UUID: String]
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
        links = Dictionary(stored.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } }, uniquingKeysWith: { first, _ in first })
    }

    func apply(_ workouts: [WorkoutSummary]) -> [WorkoutSummary] {
        guard !links.isEmpty else { return workouts }
        return workouts.map { workout in
            guard let text = links[workout.id] else { return workout }
            var copy = workout
            copy.plannedDay = text.isEmpty ? nil : WorkoutSummary.plannedDay(from: text)
            return copy
        }
    }

    /// `day == nil`: la carrera cuenta para el día en que se corrió.
    func link(_ id: UUID, to day: Date?) {
        links[id] = day.map { WorkoutSummary.plannedDayString($0) } ?? ""
        defaults.set(Dictionary(uniqueKeysWithValues: links.map { ($0.key.uuidString, $0.value) }), forKey: Self.key)
    }
}

/// Marcar con qué carrera hiciste una sesión pasada del plan (por ejemplo, las series del
/// martes corridas el lunes).
struct PlanSessionLinkView: View {
    let session: PlannedSession
    let runs: [WorkoutSummary]
    @AppStorage(AppPreferences.unitSystemKey) private var unitSystem: UnitSystem = .metric
    @Environment(\.dismiss) private var dismiss

    /// Carreras de 6 días antes a 6 días después de la sesión.
    private var candidates: [WorkoutSummary] {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: session.date)
        let from = calendar.date(byAdding: .day, value: -6, to: day) ?? day
        let to = calendar.date(byAdding: .day, value: 7, to: day) ?? day
        return runs.filter { $0.activity.isRun && $0.start >= from && $0.start < to }.sorted { $0.start > $1.start }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if candidates.isEmpty {
                        Text("No hay carreras cerca de ese día.")
                            .foregroundStyle(.halsynSecondaryText)
                    }
                    ForEach(candidates) { run in
                        let linked = Calendar.current.isDate(run.planDay, inSameDayAs: session.date)
                        Button {
                            // Tocar la ya marcada la devuelve a su día.
                            SessionLinkStore.shared.link(run.id, to: linked && !Calendar.current.isDate(run.start, inSameDayAs: session.date) ? nil : session.date)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(run.start, format: .dateTime.weekday(.wide).day().month())
                                        .foregroundStyle(.halsynPrimaryText)
                                    Text(verbatim: "\(run.distanceMeters.map { HalsynFormat.distance(meters: $0, unit: unitSystem) } ?? "—") \(unitSystem.distanceUnitSymbol) · \(HalsynFormat.duration(run.duration))")
                                        .font(.halsynCaption)
                                        .foregroundStyle(.halsynSecondaryText)
                                }
                                Spacer()
                                if linked {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.halsynPositive)
                                }
                            }
                        }
                    }
                } header: {
                    Text("¿Con qué carrera la hiciste?")
                } footer: {
                    Text("Si hiciste la sesión otro día, elige esa carrera y el plan la da por hecha. Tocar la marcada la devuelve a su día. Las sesiones que empiezas desde el reloj ya quedan marcadas solas.")
                }
            }
            .navigationTitle(Text(LocalizedStringKey(session.kind.title)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cerrar") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
