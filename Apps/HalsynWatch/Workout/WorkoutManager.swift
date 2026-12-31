import CoreLocation
import Foundation
import HalsynCore
import HalsynHealthKit
import HealthKit
import Observation
import WatchKit

/// Gestiona una carrera (SPRING) o una salida en bici (CYKEL) real en el Apple Watch.
///
/// - En bici: distancia de `distanceCycling`, potencia y cadencia de los
///   sensores Bluetooth emparejados con el reloj (si los hay), vuelta
///   automática de bici y sin alertas de ritmo.
/// - `HKWorkoutSession` + `HKLiveWorkoutBuilder`: estado, FC, distancia y energía
///   en vivo; al terminar guarda el entrenamiento en Apple Health (una sola vez:
///   el iPhone nunca escribe entrenamientos, así no hay duplicados).
/// - Core Location + `HKWorkoutRouteBuilder`: ruta GPS en exteriores (solo los
///   puntos que el filtro considera fiables).
/// - `RunSessionTracker` (HalsynCore): ritmo, vueltas, tiempo activo, zonas,
///   intervalos y alertas, probado con trazas sintéticas. Usa los ajustes de
///   SPRING que llegan del iPhone (`RunSettingsStore`).
/// - Funciona sin el iPhone. Si watchOS relanza la app durante un entrenamiento,
///   `recover()` recupera la sesión activa.
@MainActor
@Observable
final class WorkoutManager: NSObject {
    static let shared = WorkoutManager()

    enum Outcome: Equatable {
        case saved
        case discarded
        case failed(String)
    }

    private(set) var tracker = RunSessionTracker()
    private(set) var isIndoor = false
    /// Caminata en lugar de carrera (mismas pantallas y guardado).
    private(set) var isWalking = false
    /// Salida en bici (CYKEL): otras pantallas, otra distancia y sensores de bici.
    private(set) var isCycling = false
    /// Plan de intervalos de la carrera actual (`nil` = libre).
    private(set) var plan: IntervalPlan?
    /// Pantallas de métricas de esta carrera (fijadas al empezar).
    private(set) var screens: [WorkoutScreenProfile] = [.easyRun]
    /// Orden de las pantallas de la sesión, elegido en el iPhone.
    private(set) var pageOrder: [RunPage] = RunSettings().pageOrder
    /// Puntos fiables de la ruta, reducidos para el mapa.
    private(set) var routeCoordinates: [CLLocationCoordinate2D] = []
    /// Último aviso (vuelta, paso de intervalo, alerta) para mostrarlo unos segundos.
    private(set) var banner: Banner?
    /// Cuenta atrás antes de empezar (3, 2, 1); `nil` fuera de ella.
    private(set) var countdown: Int?
    /// Permiso de ubicación (para avisar en SPRING y CYKEL si falta o es "una vez").
    private(set) var locationAuthorization: CLAuthorizationStatus = .notDetermined

    struct Banner: Equatable {
        let id = UUID()
        let title: String
        let detail: String?
        let date: Date
    }
    private(set) var outcome: Outcome?
    private(set) var errorMessage: String?
    /// Resumen congelado al terminar (para la pantalla final).
    private(set) var finalSnapshot: RunSnapshot?
    /// Récords de la carrera que terminó (1.º, 2.º o 3.º), frente a la tabla del iPhone.
    private(set) var records: [RunRecordPlacement] = []
    /// Distancia acumulada con el tiempo de reloj (con pausas), para los mejores esfuerzos.
    @ObservationIgnored private var effortTimeline: [EffortPoint] = []
    @ObservationIgnored private var effortStart: Date?

    var phase: WorkoutPhase { tracker.phase }
    var isActive: Bool { warmup.isActive || phase == .preparing || phase == .running || phase == .paused || phase == .stopping }

    @ObservationIgnored let healthStore = HKHealthStore()
    /// Recuperación del pulso al terminar (opcional, se ofrece al guardar).
    let recoveryMeter: RecoveryMeter
    /// Calentamiento previo de los planes (no se graba).
    let warmup: WarmupSession
    /// Minutos de la medición de recuperación que reemplaza a la vuelta a la
    /// calma del plan (`nil` = sin plan, o la calma va dentro del entrenamiento).
    @ObservationIgnored private var cooldownRecoveryMinutes: Int?
    /// Lecturas de FC de los últimos segundos (para la FC al terminar).
    @ObservationIgnored private var recentHeartRates: [(date: Date, bpm: Double)] = []
    @ObservationIgnored private var measuresRecovery = false
    /// Desde cuándo está en pausa (el ejercicio terminó ahí, no al tocar Terminar).
    @ObservationIgnored private var pausedAt: Date?
    /// Se pidió medir la recuperación pero no había pulso al terminar.
    private(set) var recoverySkipped = false
    /// Con más pausa que esto antes de terminar, la recuperación ya pasó: no se ofrece.
    static let maximumPauseForRecovery: TimeInterval = 45
    @ObservationIgnored private var session: HKWorkoutSession?
    @ObservationIgnored private var builder: HKLiveWorkoutBuilder?
    @ObservationIgnored private var routeBuilder: HKWorkoutRouteBuilder?
    @ObservationIgnored private let locationManager = CLLocationManager()
    @ObservationIgnored private var shouldSave = true
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var lastRoutePoint: CLLocation?
    /// Último envío al iPhone para la pantalla bloqueada.
    @ObservationIgnored private var lastMirrorSend = Date.distantPast
    /// Día de la sesión del plan de este entrenamiento (sobrevive al calentamiento previo).
    @ObservationIgnored private var plannedDay: Date?

    private override init() {
        recoveryMeter = RecoveryMeter(healthStore: healthStore)
        warmup = WarmupSession(healthStore: healthStore)
        super.init()
        locationManager.delegate = self
        locationManager.activityType = .fitness
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        locationManager.distanceFilter = kCLDistanceFilterNone
        // Con la pantalla apagada (muñeca bajada) siguen llegando puntos: si no, la
        // ruta y el mapa se cortaban al primer kilómetro. Requiere el modo de
        // segundo plano «location» (project.yml).
        locationManager.allowsBackgroundLocationUpdates = true
        locationAuthorization = locationManager.authorizationStatus
        rememberLocationStatus(locationAuthorization)
        UserDefaults.standard.removeObject(forKey: "halsyn.watch.locationAsked")
    }

    /// El permiso de ubicación se perdió desde la última vez (ver `init`).
    private(set) var locationWasReset = false
    static let locationStatusKey = "halsyn.watch.locationStatus"

    private func rememberLocationStatus(_ status: CLAuthorizationStatus) {
        let defaults = UserDefaults.standard
        let previous = (defaults.object(forKey: Self.locationStatusKey) as? Int).flatMap { CLAuthorizationStatus(rawValue: Int32($0)) }
        guard previous != status else { return }
        // Estaba permitida y vuelve a estar sin decidir: watchOS la olvidó (pasa con
        // «Permitir una vez», al arrancar o al volver de segundo plano).
        if status == .notDetermined, previous == .authorizedWhenInUse || previous == .authorizedAlways {
            locationWasReset = true
            PermissionLog.add("Ubicación: el reloj olvidó el permiso (¿«Permitir una vez»?)")
        }
        defaults.set(Int(status.rawValue), forKey: Self.locationStatusKey)
        // Que el reloj diga la decisión (no el estado inicial sin decidir).
        if status != .notDetermined {
            PermissionLog.add("Ubicación: \(PermissionLog.describe(status))")
        }
    }

    func snapshot(at date: Date) -> RunSnapshot {
        finalSnapshot ?? tracker.snapshot(at: date)
    }

    // MARK: Permisos

    /// Pide permisos de Salud solo si falta alguno por decidir. Se piden de una
    /// vez los de correr y los de bici, los mismos que pide el iPhone (los permisos
    /// son comunes): respondidos en cualquiera de los dos, no se vuelve a preguntar.
    private func requestAuthorization() async throws {
        guard await healthNeedsAuthorization() else { return }
        PermissionLog.add("Salud: se pidió al empezar un entrenamiento")
        try await healthStore.requestAuthorization(toShare: HealthKitTypeCatalog.watchShareTypes, read: HealthKitTypeCatalog.watchReadTypes)
    }

    /// `true` si hay permisos de Salud sin responder (no dice si se negaron:
    /// HealthKit no lo revela para la lectura).
    func healthNeedsAuthorization() async -> Bool {
        let status = try? await healthStore.statusForAuthorizationRequest(toShare: HealthKitTypeCatalog.watchShareTypes, read: HealthKitTypeCatalog.watchReadTypes)
        return status != .unnecessary
    }

    /// Desde la pantalla de permisos, sin entrenamiento en marcha.
    func requestHealthAuthorization() async {
        PermissionLog.add("Salud: se pidió desde Permisos")
        try? await healthStore.requestAuthorization(toShare: HealthKitTypeCatalog.watchShareTypes, read: HealthKitTypeCatalog.watchReadTypes)
    }

    /// La ubicación se pide solo si aún no hay respuesta. Si watchOS la olvida
    /// («Permitir una vez»), SPRING, CYKEL y Permisos lo explican.
    func requestLocationIfNeeded() {
        locationAuthorization = locationManager.authorizationStatus
        rememberLocationStatus(locationAuthorization)
        guard locationAuthorization == .notDetermined else { return }
        PermissionLog.add("Ubicación: se pidió")
        locationManager.requestWhenInUseAuthorization()
    }

    /// Ubicación olvidada y aún sin volver a permitir: se avisa cómo dejarla fija.
    var locationWasAllowedOnce: Bool {
        locationWasReset && locationAuthorization == .notDetermined
    }

    var locationDenied: Bool {
        locationAuthorization == .denied || locationAuthorization == .restricted
    }

    // MARK: Ciclo de vida

    /// `plannedDay`: día de la sesión del plan que se corre (puede ser otro día que hoy):
    /// se guarda con el entrenamiento para que el plan la dé por hecha.
    func start(indoor: Bool, walking: Bool = false, plan: IntervalPlan? = nil, plannedDay: Date? = nil) async {
        guard !isActive else { return }
        self.plannedDay = plannedDay
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = walking ? .walking : .running
        configuration.locationType = indoor ? .indoor : .outdoor
        await start(configuration: configuration, plan: plan)
    }

    /// Salida en bici (CYKEL), en exterior o en rodillo.
    func startRide(indoor: Bool) async {
        guard !isActive else { return }
        plannedDay = nil
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .cycling
        configuration.locationType = indoor ? .indoor : .outdoor
        await start(configuration: configuration)
    }

    /// Inicia con una configuración (también la que envía el iPhone con `startWatchApp`).
    func start(configuration: HKWorkoutConfiguration, plan: IntervalPlan? = nil) async {
        guard !isActive else { return }
        let cycling = configuration.activityType == .cycling
        // Los intervalos son de carrera: en bici no se usan. El calentamiento va
        // antes y sin grabar; la calma, si se mide la recuperación, va después.
        let settings = RunSettingsStore.shared.settings
        let layout = cycling ? nil : plan.map {
            IntervalSessionLayout(plan: $0, measuresRecovery: settings.offersRecovery, defaultRecoveryMinutes: settings.recoveryDuration)
        }
        if let layout, let goal = layout.warmup, var rest = plan {
            rest.warmup = nil
            if configuration.locationType != .indoor { requestLocationIfNeeded() }
            await warmup.start(configuration: configuration, goal: goal) { [weak self] in
                await self?.start(configuration: configuration, plan: rest)
            }
            return
        }
        reset(plan: layout?.recorded, cycling: cycling)
        cooldownRecoveryMinutes = layout?.recoveryMinutes
        isIndoor = configuration.locationType == .indoor
        isWalking = configuration.activityType == .walking
        tracker.handle(.start, at: .now)
        do {
            try await requestAuthorization()
            let session = try HKWorkoutSession(healthStore: healthStore, configuration: configuration)
            let builder = session.associatedWorkoutBuilder()
            let dataSource = HKLiveWorkoutDataSource(healthStore: healthStore, workoutConfiguration: configuration)
            if cycling {
                // Los sensores Bluetooth emparejados con el reloj se recogen solos;
                // se activan también aquí por si la configuración no los incluye.
                for identifier in [HKQuantityTypeIdentifier.distanceCycling, .cyclingPower, .cyclingCadence, .cyclingSpeed] {
                    dataSource.enableCollection(for: HKQuantityType(identifier), predicate: nil)
                }
            }
            if configuration.activityType == .running {
                // Dinámica de carrera (Apple Watch SE 2, Series 6 o posterior): se pide
                // explícitamente para que quede guardada con la carrera.
                for identifier in [HKQuantityTypeIdentifier.runningSpeed, .runningPower, .runningStrideLength, .runningVerticalOscillation, .runningGroundContactTime] {
                    dataSource.enableCollection(for: HKQuantityType(identifier), predicate: nil)
                }
            }
            builder.dataSource = dataSource
            session.delegate = self
            builder.delegate = self
            self.session = session
            self.builder = builder

            if !isIndoor {
                routeBuilder = HKWorkoutRouteBuilder(healthStore: healthStore, device: nil)
                requestLocationIfNeeded()
                locationManager.startUpdatingLocation()
            }

            // Cuenta atrás 3-2-1: mientras, los sensores (pulso y GPS) se preparan.
            session.prepare()
            for value in stride(from: 3, through: 1, by: -1) {
                countdown = value
                WKInterfaceDevice.current().play(.click)
                try await Task.sleep(for: .seconds(1))
            }
            countdown = nil

            let start = Date()
            session.startActivity(with: start)
            try await builder.beginCollection(at: start)
            startMirroring(session)
            startTicker()
        } catch {
            fail(error)
        }
    }

    /// Recupera una sesión activa tras un cierre inesperado de la app.
    func recover() async {
        do {
            let recovered: HKWorkoutSession? = try await healthStore.recoverActiveWorkoutSession()
            guard let session = recovered else { return }
            // Una medición de recuperación interrumpida no se retoma: se cierra sin guardar.
            if session.workoutConfiguration.activityType == .cooldown {
                session.end()
                return
            }
            // El plan de intervalos no se conserva tras un cierre: la carrera sigue como libre.
            reset(plan: nil, cycling: session.workoutConfiguration.activityType == .cycling)
            let builder = session.associatedWorkoutBuilder()
            session.delegate = self
            builder.delegate = self
            self.session = session
            self.builder = builder
            isIndoor = session.workoutConfiguration.locationType == .indoor
            isWalking = session.workoutConfiguration.activityType == .walking
            tracker.handle(.start, at: session.startDate ?? .now)
            tracker.handle(.began, at: session.startDate ?? .now)
            startMirroring(session)
            if session.state == .paused {
                tracker.handle(.pause, at: .now)
            }
            if !isIndoor {
                // Los puntos anteriores al cierre no se pueden recuperar: la ruta
                // continúa desde aquí (documentado en RUNNING_ENGINE.md).
                routeBuilder = HKWorkoutRouteBuilder(healthStore: healthStore, device: nil)
                locationManager.startUpdatingLocation()
            }
            startTicker()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func pause() {
        session?.pause()
    }

    func resume() {
        session?.resume()
    }

    func togglePause() {
        phase == .paused ? resume() : pause()
    }

    func markLap() {
        guard tracker.markLap(at: .now) != nil else { return }
        WKInterfaceDevice.current().play(.click)
        handleCues()
    }

    /// Se ofrece medir la recuperación al terminar: ajuste del iPhone, pulso en los
    /// últimos segundos de ejercicio y, si está en pausa, que la pausa sea corta.
    var offersRecovery: Bool {
        let stop = pausedAt ?? .now
        guard RunSettingsStore.shared.settings.offersRecovery,
              Date.now.timeIntervalSince(stop) <= Self.maximumPauseForRecovery else { return false }
        return HeartRateRecovery.endHeartRate(recentHeartRates, end: stop) != nil
    }

    /// Termina la carrera. `save == false` la descarta sin escribir en Apple Health.
    /// Con `measureRecovery`, tras guardar se mide cómo baja el pulso.
    func end(save: Bool, measureRecovery: Bool = false) {
        shouldSave = save
        measuresRecovery = save && measureRecovery
        locationManager.stopUpdatingLocation()
        if let session {
            session.end()
        } else {
            finalSnapshot = tracker.snapshot(at: .now)
            outcome = .discarded
        }
    }

    /// Vuelve al estado inicial tras ver el resumen.
    func dismissSummary() {
        plannedDay = nil
        recoveryMeter.close()
        reset()
    }

    private func reset(plan: IntervalPlan? = nil, cycling: Bool = false) {
        let settings = RunSettingsStore.shared.settings
        isCycling = cycling
        tracker = cycling
            ? RunSessionTracker(settings: settings.forRide(), gpsConfiguration: .cycling)
            : RunSessionTracker(settings: settings, plan: plan)
        self.plan = plan
        screens = settings.validScreens
        pageOrder = settings.pageOrder
        routeCoordinates = []
        lastRoutePoint = nil
        banner = nil
        countdown = nil
        ticker?.cancel()
        ticker = nil
        outcome = nil
        errorMessage = nil
        finalSnapshot = nil
        records = []
        effortTimeline = []
        effortStart = nil
        shouldSave = true
        measuresRecovery = false
        cooldownRecoveryMinutes = nil
        recoveryDecision = nil
        recoverySkipped = false
        pausedAt = nil
        recentHeartRates = []
        session = nil
        builder = nil
        routeBuilder = nil
    }

    private func fail(_ error: Error) {
        ticker?.cancel()
        locationManager.stopUpdatingLocation()
        tracker.handle(.fail, at: .now)
        errorMessage = error.localizedDescription
        outcome = .failed(error.localizedDescription)
        // Si la sesión de Salud llegó a abrirse, se cierra: si no, seguía activa en
        // segundo plano (batería y pulso encendidos) aunque la pantalla dijera que falló.
        if let session, session.state != .ended, session.state != .stopped {
            shouldSave = false
            session.end()
        }
    }

    // MARK: Eventos (en el hilo principal)

    fileprivate func sessionChanged(to state: HKWorkoutSessionState, at date: Date) {
        switch state {
        case .running:
            if tracker.phase == .preparing {
                tracker.handle(.began, at: date)
                WKInterfaceDevice.current().play(.start)
            } else if tracker.phase == .paused {
                pausedAt = nil
                tracker.handle(.resume, at: date)
                WKInterfaceDevice.current().play(.start)
                sendLiveUpdate(force: true)
            }
        case .paused:
            pausedAt = date
            tracker.handle(.pause, at: date)
            WKInterfaceDevice.current().play(.stop)
            sendLiveUpdate(force: true)
        case .stopped:
            if case .failed = outcome { break }
            tracker.handle(.end, at: date)
        case .ended:
            if case .failed = outcome {
                // Cierre de una sesión que falló al empezar: el estado ya es «falló».
            } else if tracker.phase != .stopping {
                tracker.handle(.end, at: date)
            }
            Task { await finish(at: date) }
        default:
            break
        }
    }

    private func finish(at date: Date) async {
        ticker?.cancel()
        locationManager.stopUpdatingLocation()
        guard let builder else { return }
        if case .failed = outcome {
            // Falló al empezar: se cierra sin guardar y se deja el aviso del error.
            try? await builder.endCollection(at: date)
            builder.discardWorkout()
            routeBuilder?.discard()
            return
        }
        do {
            try await builder.endCollection(at: date)
            if shouldSave {
                // Interior o exterior explícito (HÅLSYN lo usa para distinguir cinta y rodillo)
                // y desnivel positivo medido con el GPS (Salud lo muestra en el entrenamiento).
                var metadata: [String: Any] = [HKMetadataKeyIndoorWorkout: isIndoor]
                if let plannedDay {
                    metadata[WorkoutSummary.plannedDayMetadataKey] = WorkoutSummary.plannedDayString(plannedDay)
                }
                if !isIndoor, let gain = tracker.snapshot(at: date).elevationGain, gain > 0 {
                    metadata[HKMetadataKeyElevationAscended] = HKQuantity(unit: .meter(), doubleValue: gain.rounded())
                }
                try? await builder.addMetadata(metadata)
                let workout = try await builder.finishWorkout()
                if let workout, let routeBuilder, !isIndoor {
                    _ = try await routeBuilder.finishRoute(with: workout, metadata: nil)
                }
                outcome = .saved
                evaluateRecords(id: workout?.uuid ?? UUID(), start: workout?.startDate, date: date)
                // La sesión de la carrera ya terminó: ahora la de recuperación. El
                // ejercicio terminó al pausar (si se pausó) o al terminar; el pulso
                // que llegó después de ese momento ya es parte de la recuperación.
                if measuresRecovery {
                    let stop = pausedAt ?? date
                    if let endHeartRate = HeartRateRecovery.endHeartRate(recentHeartRates, end: stop) {
                        let after = recentHeartRates
                            .filter { $0.date > stop }
                            .map { RecoverySample(elapsed: $0.date.timeIntervalSince(stop), bpm: $0.bpm) }
                        let minutes = cooldownRecoveryMinutes ?? RunSettingsStore.shared.settings.recoveryDuration
                        await recoveryMeter.start(endHeartRate: endHeartRate, exerciseEnd: stop, minutes: minutes, initialSamples: after)
                    } else {
                        recoverySkipped = true
                    }
                }
            } else {
                builder.discardWorkout()
                routeBuilder?.discard()
                outcome = .discarded
            }
            tracker.handle(.finished, at: date)
            finalSnapshot = tracker.snapshot(at: date)
            WKInterfaceDevice.current().play(.success)
        } catch {
            fail(error)
            finalSnapshot = tracker.snapshot(at: date)
        }
    }

    // MARK: Récords

    private func recordKilometers(at date: Date) {
        guard !isCycling, !isWalking, tracker.phase == .running else { return }
        let snapshot = tracker.snapshot(at: date)
        let start = effortStart ?? date
        effortStart = start
        let point = EffortPoint(time: date.timeIntervalSince(start), distance: snapshot.distance)
        if point.distance > (effortTimeline.last?.distance ?? -1) { effortTimeline.append(point) }
    }

    /// Compara la carrera con tus mejores marcas y avisa si queda 1.ª, 2.ª o 3.ª.
    private func evaluateRecords(id: UUID, start: Date?, date: Date) {
        guard !isCycling, !isWalking else { return }
        let snapshot = tracker.snapshot(at: date)
        let entry = RunRecords.entry(id: id, date: start ?? date.addingTimeInterval(-snapshot.elapsed), distance: snapshot.distance, duration: snapshot.elapsed, timeline: isIndoor ? [] : effortTimeline)
        let store = RunSettingsStore.shared
        records = store.recordBoard.placements(for: entry).sorted { $0.rank < $1.rank }
        store.addRecord(entry)
        if !records.isEmpty {
            // El resumen los muestra arriba; una vibración distinta para que lo notes.
            WKInterfaceDevice.current().play(.notification)
        }
    }

    // MARK: Seguir corriendo tras el objetivo

    /// Objetivo cumplido con medición de recuperación pendiente: desde cuándo y con qué distancia.
    @ObservationIgnored private var recoveryDecision: (start: Date, distance: Double)?
    /// Segundos que se miran antes de decidir.
    static let recoveryDecisionSeconds: TimeInterval = 20
    /// Más rápido que esto (≈ 8:45 /km) es seguir corriendo; más lento, caminar o parar.
    static let keepRunningSpeed = 1.9

    /// Si al cumplir el objetivo paras (pausa) o caminas, termina y mide la recuperación;
    /// si sigues corriendo, sigue grabando como carrera libre.
    private func decideRecovery(at date: Date) {
        guard let decision = recoveryDecision, phase == .running || phase == .paused else { return }
        if phase == .paused {
            recoveryDecision = nil
            end(save: true, measureRecovery: true)
            return
        }
        let elapsed = date.timeIntervalSince(decision.start)
        guard elapsed >= Self.recoveryDecisionSeconds else { return }
        recoveryDecision = nil
        let speed = (tracker.snapshot(at: date).distance - decision.distance) / elapsed
        if speed >= Self.keepRunningSpeed {
            // Sigue la carrera: al terminar con «Terminar» se ofrece medir la recuperación.
            WKInterfaceDevice.current().play(.click)
            banner = Banner(title: String(localized: "Sigues corriendo"), detail: String(localized: "Carrera libre: sigo grabando"), date: .now)
            if RunSettingsStore.shared.settings.cues.intervals {
                VoiceCoach.shared.say(String(localized: "Sigues corriendo. Sigo grabando."))
            }
        } else {
            VoiceCoach.shared.say(String(localized: "Vuelta a la calma: mido tu recuperación."))
            end(save: true, measureRecovery: true)
        }
    }

    /// Cada segundo: pasos de intervalos por tiempo y alertas.
    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.tracker.tick(at: .now)
                self.handleCues()
                self.decideRecovery(at: .now)
                self.sendLiveUpdate()
            }
        }
    }

    // MARK: Pantalla bloqueada del iPhone

    /// La sesión se refleja en el iPhone: HealthKit abre HÅLSYN allí (en
    /// segundo plano) y la app muestra la carrera en la pantalla bloqueada.
    private func startMirroring(_ session: HKWorkoutSession) {
        lastMirrorSend = .distantPast
        session.startMirroringToCompanionDevice { _, _ in }
    }

    /// Cada 5 s (o al pausar) manda al iPhone tiempo, distancia, ritmo y pulso.
    private func sendLiveUpdate(force: Bool = false) {
        guard let session, force || Date.now.timeIntervalSince(lastMirrorSend) >= 5 else { return }
        lastMirrorSend = .now
        let snapshot = tracker.snapshot(at: .now)
        var step: String?
        if let interval = snapshot.interval {
            let key = plan?.kind.label(for: interval.step.kind) ?? interval.step.kind.label
            var text = Bundle.main.localizedString(forKey: key, value: nil, table: nil)
            if let repetition = interval.step.repetition {
                text += " \(repetition)/\(plan?.repeats ?? repetition)"
            }
            step = text
        }
        let target = snapshot.interval?.step.paceTarget
        let update = RunLiveUpdate(
            activity: isCycling ? .ride : (isWalking ? .walk : .run),
            elapsed: snapshot.elapsed,
            isPaused: snapshot.phase == .paused,
            distance: snapshot.distance,
            pace: snapshot.currentPace?.secondsPerKilometer,
            heartRate: snapshot.heartRate,
            step: step,
            paceFastest: target?.fastest,
            paceSlowest: target?.slowest,
            metric: RunSettingsStore.shared.settings.unitSystem == .metric
        )
        guard let data = try? JSONEncoder().encode(update) else { return }
        session.sendToRemoteWorkoutSession(data: data) { _, _ in }
    }

    /// Hápticos y aviso en pantalla para cada evento de la carrera.
    private func handleCues() {
        let unit = RunSettingsStore.shared.settings.unitSystem
        let cues = RunSettingsStore.shared.settings.cues
        for cue in tracker.consumeCues() {
            let haptic: WKHapticType
            let title: String
            var detail: String?
            var spoken: String?
            switch cue {
            case let .autoLap(lap):
                haptic = .notification
                title = String(localized: "Vuelta \(lap.index)")
                detail = isCycling
                    ? Speed(pace: lap.pace).map { "\($0.formatted(in: unit)) \(unit.speedUnitSymbol)" }
                    : lap.pace.map { "\($0.formatted(in: unit)) \(unit.paceUnitSymbol)" }
                spoken = lapPhrase(lap, unit: unit)
            case let .intervalStep(progress):
                switch progress.step.kind {
                case .work: haptic = .start
                case .recovery, .cooldown: haptic = .stop
                case .warmup: haptic = .click
                }
                let style = plan?.kind ?? .intervals
                title = Bundle.main.localizedString(forKey: style.title(for: progress.step.kind), value: nil, table: nil)
                detail = progress.step.repetition.map { "\($0)/\(plan?.repeats ?? $0)" }
                // Al terminar una serie, su ritmo (solo ese tramo).
                let finishedSeries = tracker.snapshot(at: .now).intervalResults.last.flatMap { $0.step.kind == .work ? $0 : nil }
                if let pace = finishedSeries?.pace {
                    detail = [detail, "\(pace.formatted(in: unit)) \(unit.paceUnitSymbol)"].compactMap { $0 }.joined(separator: " · ")  // nolocalize
                }
                let seriesPace = finishedSeries?.pace.map { seriesPhrase($0, unit: unit) }
                if !cues.intervals {
                    spoken = nil
                } else if progress.step.kind == .work, let repetition = progress.step.repetition {
                    let total = plan?.repeats ?? repetition
                    switch style {
                    case .hills: spoken = String(localized: "Repecho \(repetition) de \(total). ¡Arriba!")
                    case .fartlek: spoken = String(localized: "Rápido, \(repetition) de \(total).")
                    case .long: spoken = title
                    case .intervals: spoken = String(localized: "Serie \(repetition) de \(total). ¡Vamos!")
                    }
                } else {
                    spoken = [seriesPace, title].compactMap { $0 }.joined(separator: " ")
                }
            case .intervalsCompleted:
                haptic = .success
                // Ritmo de la última serie, si el plan termina con ella.
                let lastSeries = tracker.snapshot(at: .now).intervalResults.last.flatMap { $0.step.kind == .work ? $0.pace : nil }
                if let lastSeries { detail = "\(lastSeries.formatted(in: unit)) \(unit.paceUnitSymbol)" }  // nolocalize
                if cues.intervals, let lastSeries, cooldownRecoveryMinutes == nil { VoiceCoach.shared.say(seriesPhrase(lastSeries, unit: unit)) }
                if cooldownRecoveryMinutes != nil {
                    // La vuelta a la calma del plan es la medición de recuperación, pero no
                    // se corta de golpe: si sigues corriendo, sigue grabando (ver `decideRecovery`).
                    title = String(localized: "Objetivo cumplido")
                    detail = String(localized: "Si paras o caminas, mido tu recuperación")
                    spoken = cues.intervals ? String(localized: "Objetivo cumplido. Si paras o caminas, mido tu recuperación. Si sigues corriendo, sigo grabando.") : nil
                    let snapshot = tracker.snapshot(at: .now)
                    recoveryDecision = (start: .now, distance: snapshot.distance)
                } else if plan?.isGoalRun == true {
                    title = String(localized: "Objetivo cumplido")
                    spoken = cues.intervals ? title : nil
                } else {
                    title = String(localized: "Intervalos completados")
                    spoken = cues.intervals ? title : nil
                }
            case let .alert(alert):
                switch alert {
                case .paceTooFast, .heartRateAboveZone: haptic = .directionDown
                case .paceTooSlow, .heartRateBelowZone: haptic = .directionUp
                case .paceBackInRange, .heartRateBackInZone: haptic = .click
                }
                title = Bundle.main.localizedString(forKey: alert.title, value: nil, table: nil)
                spoken = cues.alerts ? title : nil
            }
            WKInterfaceDevice.current().play(haptic)
            if let spoken { VoiceCoach.shared.say(spoken) }
            banner = Banner(title: title, detail: detail, date: .now)
        }
    }

    /// «Serie a 4 minutos 32 segundos por kilómetro.»
    private func seriesPhrase(_ pace: Pace, unit: UnitSystem) -> String {
        let paceText = CoachPhrases.spoken(pace, unit: unit)
        return unit == .imperial
            ? String(localized: "Serie a \(paceText) por milla.")
            : String(localized: "Serie a \(paceText) por kilómetro.")
    }

    /// Lo que dice la voz en una vuelta automática, según lo elegido en Ajustes
    /// (`nil` si esta vuelta no toca o los avisos de vueltas están apagados).
    private func lapPhrase(_ lap: Lap, unit: UnitSystem) -> String? {
        let cues = RunSettingsStore.shared.settings.cues
        let laps = tracker.lapTracker.laps.prefix(lap.index)
        // Solo cuentan las automáticas: una vuelta manual no corre la cuenta.
        let ordinal = laps.filter { $0.trigger == .automatic }.count
        guard cues.speaksLap(ordinal) else { return nil }
        // Distancia real al cerrar la vuelta (con las manuales incluidas).
        let covered = laps.reduce(0) { $0 + $1.distance }
        let lapUnits = Int((lap.distance / unit.metersPerDistanceUnit).rounded())
        let wholeUnits = lapUnits > 0 && abs(lap.distance - Double(lapUnits) * unit.metersPerDistanceUnit) < 1
        let number = wholeUnits ? Int((covered / unit.metersPerDistanceUnit).rounded()) : nil
        let title = CoachPhrases.lapTitle(unitNumber: number, lapNumber: ordinal, unit: unit)
        let snapshot = tracker.snapshot(at: .now)
        if isCycling {
            return CoachPhrases.rideLap(title: title, lapSpeed: Speed(pace: lap.pace), lapUnits: wholeUnits ? lapUnits : 0, averageSpeed: Speed(pace: snapshot.averagePace), heartRate: snapshot.heartRate, elapsed: snapshot.elapsed, unit: unit, cues: cues)
        }
        return CoachPhrases.runLap(title: title, lapPace: lap.pace, averagePace: snapshot.averagePace, heartRate: snapshot.heartRate, elapsed: snapshot.elapsed, unit: unit, cues: cues)
    }

    fileprivate func collected(_ values: CollectedValues, at date: Date) {
        if let distance = isCycling ? values.cyclingDistance : values.distance {
            tracker.updateDistance(total: distance, at: date)
            recordKilometers(at: date)
        }
        if let heartRate = values.heartRate {
            tracker.addHeartRate(heartRate, at: date)
            recentHeartRates.append((date, heartRate))
            recentHeartRates.removeAll { date.timeIntervalSince($0.date) > 60 }
        }
        if let energy = values.energy {
            tracker.updateActiveEnergy(total: energy)
        }
        if isCycling {
            if let power = values.cyclingPower {
                tracker.updateCyclingPower(power, average: values.averageCyclingPower, at: date)
            }
            if let cadence = values.cadence {
                tracker.updateCadence(cadence, average: values.averageCadence, at: date)
            }
        } else if let power = values.runningPower {
            tracker.updatePower(power)
        }
        handleCues()
    }

    fileprivate func received(locations: [CLLocation]) {
        var reliable: [CLLocation] = []
        for location in locations {
            let sample = LocationSample(
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                altitude: location.verticalAccuracy >= 0 ? location.altitude : nil,
                horizontalAccuracy: location.horizontalAccuracy,
                verticalAccuracy: location.verticalAccuracy >= 0 ? location.verticalAccuracy : nil,
                timestamp: location.timestamp
            )
            if tracker.addLocation(sample) {
                reliable.append(location)
            }
        }
        recordKilometers(at: .now)
        handleCues()
        for location in reliable where lastRoutePoint.map({ location.distance(from: $0) >= 10 }) ?? true {
            routeCoordinates.append(location.coordinate)
            lastRoutePoint = location
        }
        guard !reliable.isEmpty, let routeBuilder else { return }
        let points = reliable
        Task {
            try? await routeBuilder.insertRouteData(points)
        }
    }
}

/// Valores que entrega `HKLiveWorkoutBuilder` en una actualización.
struct CollectedValues: Sendable {
    var distance: Double?
    var cyclingDistance: Double?
    var heartRate: Double?
    var energy: Double?
    var runningPower: Double?
    var cyclingPower: Double?
    var averageCyclingPower: Double?
    var cadence: Double?
    var averageCadence: Double?
}

// MARK: - Delegados (se llaman fuera del hilo principal)

extension WorkoutManager: HKWorkoutSessionDelegate {
    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState, from fromState: HKWorkoutSessionState, date: Date) {
        Task { @MainActor in
            self.sessionChanged(to: toState, at: date)
        }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor in
            self.errorMessage = message
        }
    }
}

extension WorkoutManager: HKLiveWorkoutBuilderDelegate {
    nonisolated func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}

    nonisolated func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf collectedTypes: Set<HKSampleType>) {
        var values = CollectedValues()
        let perMinute = HKUnit.count().unitDivided(by: .minute())
        for type in collectedTypes {
            guard let quantityType = type as? HKQuantityType, let statistics = workoutBuilder.statistics(for: quantityType) else { continue }
            switch quantityType {
            case HKQuantityType(.distanceWalkingRunning):
                values.distance = statistics.sumQuantity()?.doubleValue(for: .meter())
            case HKQuantityType(.distanceCycling):
                values.cyclingDistance = statistics.sumQuantity()?.doubleValue(for: .meter())
            case HKQuantityType(.heartRate):
                values.heartRate = statistics.mostRecentQuantity()?.doubleValue(for: perMinute)
            case HKQuantityType(.activeEnergyBurned):
                values.energy = statistics.sumQuantity()?.doubleValue(for: .kilocalorie())
            case HKQuantityType(.runningPower):
                // Solo si el reloj la mide y la entrega en vivo; si no, el campo queda en "--".
                values.runningPower = statistics.mostRecentQuantity()?.doubleValue(for: .watt())
            case HKQuantityType(.cyclingPower):
                // Medidor de potencia Bluetooth emparejado con el reloj.
                values.cyclingPower = statistics.mostRecentQuantity()?.doubleValue(for: .watt())
                values.averageCyclingPower = statistics.averageQuantity()?.doubleValue(for: .watt())
            case HKQuantityType(.cyclingCadence):
                values.cadence = statistics.mostRecentQuantity()?.doubleValue(for: perMinute)
                values.averageCadence = statistics.averageQuantity()?.doubleValue(for: perMinute)
            default:
                break
            }
        }
        let now = Date()
        let collected = values
        Task { @MainActor in
            self.collected(collected, at: now)
        }
    }
}

extension WorkoutManager: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in
            self.received(locations: locations)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.locationAuthorization = status
            self.rememberLocationStatus(status)
        }
    }
}
