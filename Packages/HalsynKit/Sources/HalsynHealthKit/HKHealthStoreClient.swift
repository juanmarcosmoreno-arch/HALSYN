#if canImport(HealthKit) && (os(iOS) || os(watchOS))
import CoreLocation
import Foundation
import HalsynCore
import HealthKit

/// Implementación de `HealthStoreClient` sobre `HKHealthStore`.
///
/// Capa fina: traduce consultas de HealthKit a tipos de HalsynCore. Toda la
/// semántica (ventanas, sueño, estados) vive en `LiveHealthDataProvider`.
/// - Las estadísticas usan `HKStatisticsCollectionQueryDescriptor`, que combina
///   las fuentes según la prioridad del usuario en Salud (sin duplicados).
/// - Se pide la lectura de la app y, de paso, lo que lee y escribe el reloj en
///   los entrenamientos (los permisos son comunes al iPhone y al reloj).
public final class HKHealthStoreClient: HealthStoreClient, @unchecked Sendable {
    // HKHealthStore es seguro entre hilos según la documentación de Apple.
    private let store: HKHealthStore

    public init(store: HKHealthStore = HKHealthStore()) {
        self.store = store
    }

    public var isHealthDataAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    // MARK: Autorización

    public func shouldRequestAuthorization() async throws -> Bool {
        do {
            let status = try await store.statusForAuthorizationRequest(toShare: Self.shareTypes, read: HealthKitTypeCatalog.allReadTypes)
            return status != .unnecessary
        } catch {
            throw Self.map(error)
        }
    }

    /// Escritura: lo del reloj y, solo en el iPhone, el peso de la balanza.
    private static var shareTypes: Set<HKSampleType> {
        #if os(iOS)
        HealthKitTypeCatalog.watchShareTypes.union(HealthKitTypeCatalog.scaleShareTypes)
        #else
        HealthKitTypeCatalog.watchShareTypes
        #endif
    }

    public func requestAuthorization() async throws {
        do {
            // También lo que escribe el reloj: los permisos son comunes al iPhone y al
            // reloj, así que con una sola hoja aquí el reloj no vuelve a preguntar.
            try await store.requestAuthorization(toShare: Self.shareTypes, read: HealthKitTypeCatalog.allReadTypes)
        } catch {
            throw Self.map(error)
        }
    }

    // MARK: Consultas

    public func dailyStatistics(_ kind: MetricKind, aggregation: DailyAggregation, interval: DateInterval, calendar: Calendar) async throws -> [DailyValue] {
        guard let type = HealthKitTypeCatalog.objectType(for: kind) as? HKQuantityType,
              let unit = HealthKitTypeCatalog.unit(for: kind) else { return [] }
        let options: HKStatisticsOptions
        switch aggregation {
        case .sum: options = .cumulativeSum
        case .average: options = .discreteAverage
        case .latest: options = .mostRecent
        }
        var dayComponents = DateComponents()
        dayComponents.day = 1
        // Lo que se mide durmiendo (temperatura de muñeca) va al día en que te despiertas:
        // la muestra empieza al dormirte (la noche anterior) y, por día calendario, quedaba
        // en «ayer». Ventanas de mediodía a mediodía, con el día del final.
        let nightly = kind.isMeasuredOvernight
        let dayStart = calendar.startOfDay(for: interval.start)
        let anchor = nightly ? (calendar.date(byAdding: .hour, value: -12, to: dayStart) ?? dayStart) : dayStart
        let queryInterval = nightly ? DateInterval(start: min(anchor, interval.start), end: interval.end) : interval
        let descriptor = HKStatisticsCollectionQueryDescriptor(
            predicate: HKSamplePredicate.quantitySample(type: type, predicate: Self.predicate(for: queryInterval)),
            options: options,
            anchorDate: anchor,
            intervalComponents: dayComponents
        )
        do {
            let collection = try await descriptor.result(for: store)
            var values: [DailyValue] = []
            for statistics in collection.statistics() {
                let quantity: HKQuantity?
                switch aggregation {
                case .sum: quantity = statistics.sumQuantity()
                case .average: quantity = statistics.averageQuantity()
                case .latest: quantity = statistics.mostRecentQuantity()
                }
                if let quantity {
                    let day = nightly ? calendar.startOfDay(for: statistics.endDate) : statistics.startDate
                    values.append(DailyValue(day: day, value: quantity.doubleValue(for: unit)))
                }
            }
            return values
        } catch let error as HKError where error.code == .errorNoData {
            return []
        } catch {
            throw Self.map(error)
        }
    }

    public func mostRecentSample(_ kind: MetricKind, in interval: DateInterval) async throws -> MetricReading? {
        guard let type = HealthKitTypeCatalog.objectType(for: kind) as? HKQuantityType,
              let unit = HealthKitTypeCatalog.unit(for: kind) else { return nil }
        let descriptor = HKSampleQueryDescriptor(
            predicates: [HKSamplePredicate.quantitySample(type: type, predicate: Self.predicate(for: interval))],
            sortDescriptors: [SortDescriptor(\HKQuantitySample.endDate, order: .reverse)],
            limit: 1
        )
        do {
            guard let sample = try await descriptor.result(for: store).first else { return nil }
            return MetricReading(
                kind: kind,
                value: sample.quantity.doubleValue(for: unit),
                date: sample.endDate,
                origin: .healthKit(sourceName: sample.sourceRevision.source.name)
            )
        } catch let error as HKError where error.code == .errorNoData {
            return nil
        } catch {
            throw Self.map(error)
        }
    }

    public func sleepSamples(in interval: DateInterval) async throws -> [SleepSample] {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [HKSamplePredicate.categorySample(type: HKCategoryType(.sleepAnalysis), predicate: Self.predicate(for: interval))],
            sortDescriptors: [SortDescriptor(\HKCategorySample.startDate)]
        )
        do {
            let samples = try await descriptor.result(for: store)
            return samples.compactMap { sample in
                guard let stage = Self.sleepStage(sample.value) else { return nil }
                return SleepSample(start: sample.startDate, end: sample.endDate, stage: stage, sourceName: sample.sourceRevision.source.name)
            }
        } catch let error as HKError where error.code == .errorNoData {
            return []
        } catch {
            throw Self.map(error)
        }
    }

    public func runningWorkouts(limit: Int) async throws -> [WorkoutSummary] {
        let descriptor = HKSampleQueryDescriptor(
            // Carreras y caminatas.
            predicates: [HKSamplePredicate.workout(NSCompoundPredicate(orPredicateWithSubpredicates: [
                HKQuery.predicateForWorkouts(with: .running),
                HKQuery.predicateForWorkouts(with: .walking),
            ]))],
            sortDescriptors: [SortDescriptor(\HKWorkout.endDate, order: .reverse)],
            limit: limit
        )
        do {
            return try await descriptor.result(for: store).map(Self.summary)
        } catch let error as HKError where error.code == .errorNoData {
            return []
        } catch {
            throw Self.map(error)
        }
    }

    public func cyclingWorkouts(limit: Int) async throws -> [WorkoutSummary] {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [HKSamplePredicate.workout(HKQuery.predicateForWorkouts(with: .cycling))],
            sortDescriptors: [SortDescriptor(\HKWorkout.endDate, order: .reverse)],
            limit: limit
        )
        do {
            return try await descriptor.result(for: store).map(Self.summary)
        } catch let error as HKError where error.code == .errorNoData {
            return []
        } catch {
            throw Self.map(error)
        }
    }

    public func cyclingPowerSamples(in interval: DateInterval) async throws -> [PowerSample] {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [HKSamplePredicate.quantitySample(type: HKQuantityType(.cyclingPower), predicate: Self.predicate(for: interval))],
            sortDescriptors: [SortDescriptor(\HKQuantitySample.startDate)]
        )
        do {
            return try await descriptor.result(for: store).map {
                PowerSample(start: $0.startDate, end: $0.endDate, watts: $0.quantity.doubleValue(for: .watt()))
            }
        } catch let error as HKError where error.code == .errorNoData {
            return []
        } catch {
            throw Self.map(error)
        }
    }

    public func heartRateRecoveries(in interval: DateInterval) async throws -> [RecoveryReading] {
        let perMinute = HKUnit.count().unitDivided(by: .minute())
        let descriptor = HKSampleQueryDescriptor(
            predicates: [HKSamplePredicate.quantitySample(type: HKQuantityType(.heartRateRecoveryOneMinute), predicate: Self.predicate(for: interval))],
            sortDescriptors: [SortDescriptor(\HKQuantitySample.startDate)]
        )
        do {
            return try await descriptor.result(for: store).map { sample in
                RecoveryReading(
                    id: sample.uuid,
                    date: sample.startDate,
                    oneMinute: sample.quantity.doubleValue(for: perMinute),
                    twoMinutes: nil,
                    endHeartRate: nil,
                    origin: .healthKit(sourceName: sample.sourceRevision.source.name)
                )
            }
        } catch let error as HKError where error.code == .errorNoData {
            return []
        } catch {
            throw Self.map(error)
        }
    }

    public func latestFunctionalThresholdPower() async -> ThresholdPowerReading? {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [HKSamplePredicate.quantitySample(type: HKQuantityType(.cyclingFunctionalThresholdPower))],
            sortDescriptors: [SortDescriptor(\HKQuantitySample.endDate, order: .reverse)],
            limit: 1
        )
        guard let sample = try? await descriptor.result(for: store).first else { return nil }
        return ThresholdPowerReading(
            watts: sample.quantity.doubleValue(for: .watt()),
            date: sample.endDate,
            origin: .healthKit(sourceName: sample.sourceRevision.source.name)
        )
    }

    public func workoutRoute(workoutID: UUID) async throws -> [LocationSample] {
        do {
            let workouts = try await HKSampleQueryDescriptor(
                predicates: [HKSamplePredicate.workout(HKQuery.predicateForObject(with: workoutID))],
                sortDescriptors: [],
                limit: 1
            ).result(for: store)
            guard let workout = workouts.first else { return [] }
            let routes = try await routes(of: workout)
            var samples: [LocationSample] = []
            for route in routes {
                samples += try await locations(of: route).map(Self.sample)
            }
            return samples.sorted { $0.timestamp < $1.timestamp }
        } catch let error as HKError where error.code == .errorNoData {
            return []
        } catch {
            throw Self.map(error)
        }
    }

    public func characteristics() async -> UserCharacteristics {
        var result = UserCharacteristics()
        if let components = try? store.dateOfBirthComponents() {
            result.birthDate = Calendar(identifier: .gregorian).date(from: components)
        }
        if let sex = try? store.biologicalSex().biologicalSex {
            switch sex {
            case .female: result.sex = .female
            case .male: result.sex = .male
            default: result.sex = nil
            }
        }
        let descriptor = HKSampleQueryDescriptor(
            predicates: [HKSamplePredicate.quantitySample(type: HKQuantityType(.height))],
            sortDescriptors: [SortDescriptor(\HKQuantitySample.startDate, order: .reverse)],
            limit: 1
        )
        if let sample = try? await descriptor.result(for: store).first {
            result.heightMeters = sample.quantity.doubleValue(for: .meter())
        }
        return result
    }

    public func heartRateSamples(in interval: DateInterval) async throws -> [HeartRatePoint] {
        let beatsPerMinute = HKUnit.count().unitDivided(by: HKUnit.minute())
        let descriptor = HKSampleQueryDescriptor(
            predicates: [HKSamplePredicate.quantitySample(type: HKQuantityType(.heartRate), predicate: Self.predicate(for: interval))],
            sortDescriptors: [SortDescriptor(\HKQuantitySample.startDate)]
        )
        do {
            return try await descriptor.result(for: store).map {
                HeartRatePoint(date: $0.startDate, bpm: $0.quantity.doubleValue(for: beatsPerMinute))
            }
        } catch let error as HKError where error.code == .errorNoData {
            return []
        } catch {
            throw Self.map(error)
        }
    }

    /// Rutas asociadas a un entrenamiento (normalmente una).
    private func routes(of workout: HKWorkout) async throws -> [HKWorkoutRoute] {
        let store = self.store
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: HKSeriesType.workoutRoute(),
                predicate: HKQuery.predicateForObjects(from: workout),
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, samples, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: (samples ?? []).compactMap { $0 as? HKWorkoutRoute })
                }
            }
            store.execute(query)
        }
    }

    /// `HKWorkoutRouteQuery` entrega la ruta en lotes hasta `done`.
    private func locations(of route: HKWorkoutRoute) async throws -> [CLLocation] {
        let store = self.store
        let collector = RouteCollector()
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKWorkoutRouteQuery(route: route) { _, batch, done, error in
                collector.handle(batch: batch, done: done, error: error, continuation: continuation)
            }
            store.execute(query)
        }
    }

    private static func sample(_ location: CLLocation) -> LocationSample {
        LocationSample(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            altitude: location.verticalAccuracy >= 0 ? location.altitude : nil,
            horizontalAccuracy: location.horizontalAccuracy,
            verticalAccuracy: location.verticalAccuracy >= 0 ? location.verticalAccuracy : nil,
            timestamp: location.timestamp
        )
    }

    // MARK: Cambios

    /// Una `HKObserverQuery` por tipo; emite cuando llegan datos nuevos.
    public func changes() -> AsyncStream<Void> {
        let store = self.store
        var types: [HKSampleType] = MetricKind.allCases.compactMap { HealthKitTypeCatalog.objectType(for: $0) as? HKSampleType }
        types.append(HKObjectType.workoutType())
        // Solo se guarda el último aviso pendiente: las ráfagas se agrupan.
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            var queries: [HKObserverQuery] = []
            for type in types {
                let query = HKObserverQuery(sampleType: type, predicate: nil) { _, completionHandler, error in
                    if error == nil {
                        continuation.yield()
                    }
                    completionHandler()
                }
                queries.append(query)
                store.execute(query)
            }
            let running = queries
            continuation.onTermination = { _ in
                for query in running {
                    store.stop(query)
                }
            }
        }
    }

    // MARK: Conversión

    private static func predicate(for interval: DateInterval) -> NSPredicate {
        HKQuery.predicateForSamples(withStart: interval.start, end: interval.end, options: [])
    }

    static func sleepStage(_ rawValue: Int) -> SleepSample.Stage? {
        guard let value = HKCategoryValueSleepAnalysis(rawValue: rawValue) else { return nil }
        switch value {
        case .inBed: return .inBed
        case .awake: return .awake
        case .asleepUnspecified: return .asleepUnspecified
        case .asleepCore: return .asleepCore
        case .asleepDeep: return .asleepDeep
        case .asleepREM: return .asleepREM
        @unknown default: return nil
        }
    }

    static func summary(_ workout: HKWorkout) -> WorkoutSummary {
        let beatsPerMinute = HKUnit.count().unitDivided(by: HKUnit.minute())
        let heartRate = workout.statistics(for: HKQuantityType(.heartRate))
        let isIndoor = (workout.metadata?[HKMetadataKeyIndoorWorkout] as? Bool) ?? false
        let isRide = workout.workoutActivityType == .cycling
        let activity: WorkoutActivity
        switch workout.workoutActivityType {
        case .walking: activity = .walk
        case .cycling: activity = isIndoor ? .indoorRide : .outdoorRide
        default: activity = isIndoor ? .indoorRun : .outdoorRun
        }
        let distanceType = HKQuantityType(isRide ? .distanceCycling : .distanceWalkingRunning)
        let elevation = (workout.metadata?[HKMetadataKeyElevationAscended] as? HKQuantity)?.doubleValue(for: .meter())
        // La app Entreno guarda la temperatura y la humedad de las salidas al aire libre.
        let temperature = (workout.metadata?[HKMetadataKeyWeatherTemperature] as? HKQuantity)?.doubleValue(for: .degreeCelsius())
        let humidity = (workout.metadata?[HKMetadataKeyWeatherHumidity] as? HKQuantity)?.doubleValue(for: .percent())
        var summary = WorkoutSummary(
            id: workout.uuid,
            activity: activity,
            start: workout.startDate,
            duration: workout.duration,
            distanceMeters: workout.statistics(for: distanceType)?.sumQuantity()?.doubleValue(for: HKUnit.meter()),
            averageHeartRate: heartRate?.averageQuantity()?.doubleValue(for: beatsPerMinute),
            maxHeartRate: heartRate?.maximumQuantity()?.doubleValue(for: beatsPerMinute),
            activeEnergyKilocalories: workout.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity()?.doubleValue(for: HKUnit.kilocalorie()),
            // En bici, la del sensor de cadencia o del medidor de potencia.
            // Corriendo, pasos del propio entrenamiento / minutos (si el
            // entrenamiento guardó pasos; si no, queda vacía, no se estima).
            averageCadence: isRide
                ? workout.statistics(for: HKQuantityType(.cyclingCadence))?.averageQuantity()?.doubleValue(for: beatsPerMinute)
                : workout.statistics(for: HKQuantityType(.stepCount))?.sumQuantity().map { steps in
                    workout.duration > 0 ? steps.doubleValue(for: .count()) / (workout.duration / 60) : 0
                },
            origin: .healthKit(sourceName: workout.sourceRevision.source.name),
            averagePower: isRide ? workout.statistics(for: HKQuantityType(.cyclingPower))?.averageQuantity()?.doubleValue(for: .watt()) : nil,
            elevationGain: elevation,
            endDate: workout.endDate
        )
        if let text = workout.metadata?[WorkoutSummary.plannedDayMetadataKey] as? String {
            summary.plannedDay = WorkoutSummary.plannedDay(from: text)
        }
        if let temperature, !isIndoor {
            summary.weather = RunWeather(temperature: temperature, humidity: humidity, source: .health)
        }
        // Técnica de carrera: las medias que guardó el reloj con el entrenamiento.
        if activity.isRun {
            func average(_ identifier: HKQuantityTypeIdentifier, _ unit: HKUnit) -> Double? {
                workout.statistics(for: HKQuantityType(identifier))?.averageQuantity()?.doubleValue(for: unit)
            }
            let dynamics = RunningDynamics(
                strideLength: average(.runningStrideLength, .meter()),
                groundContactTime: average(.runningGroundContactTime, .secondUnit(with: .milli)),
                verticalOscillation: average(.runningVerticalOscillation, .meterUnit(with: .centi)),
                power: average(.runningPower, .watt())
            )
            summary.dynamics = dynamics.isEmpty ? nil : dynamics
        }
        return summary
    }

    static func map(_ error: Error) -> HealthStoreError {
        guard let error = error as? HKError else { return .failed(String(describing: error)) }
        switch error.code {
        case .errorHealthDataUnavailable, .errorHealthDataRestricted: return .unavailable
        case .errorDatabaseInaccessible: return .databaseLocked
        case .errorAuthorizationDenied, .errorAuthorizationNotDetermined: return .notAuthorized
        default: return .failed(error.localizedDescription)
        }
    }
}

/// Acumula los lotes de `HKWorkoutRouteQuery` (llegan en serie desde HealthKit)
/// y reanuda la continuación una sola vez.
private final class RouteCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var locations: [CLLocation] = []
    private var finished = false

    func handle(batch: [CLLocation]?, done: Bool, error: Error?, continuation: CheckedContinuation<[CLLocation], Error>) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        if let error {
            finished = true
            continuation.resume(throwing: error)
            return
        }
        locations += batch ?? []
        if done {
            finished = true
            continuation.resume(returning: locations)
        }
    }
}
#endif
