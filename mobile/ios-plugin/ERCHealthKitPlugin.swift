//
//  ERCHealthKitPlugin.swift
//  ERC 에코러닝크루 — Apple 건강(HealthKit) 로컬 Capacitor 플러그인
//
//  · 읽기 전용: 러닝 운동(HKWorkoutType) · 거리 · 활동 칼로리 · 평균 심박 · 경로(workoutRoute)
//  · 쓰기(toShare) 권한은 요청하지 않는다.
//  · 건강 데이터는 광고·마케팅에 절대 사용하지 않으며, 오직 ERC 랭킹 반영에만 쓴다.
//  · Xcode: App 타겟에 이 파일과 MainViewController.swift 를 추가하고,
//           Main.storyboard 의 Bridge View Controller customClass 를 MainViewController(customModule=App) 로 바꾼다.
//

import Foundation
import Capacitor
import HealthKit
import CoreLocation

@objc(ERCHealthKitPlugin)
public class ERCHealthKitPlugin: CAPPlugin, CAPBridgedPlugin {

    public let identifier = "ERCHealthKitPlugin"
    public let jsName = "ERCHealthKit"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "isAvailable", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getAuthorizationStatus", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "requestAuthorization", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "syncRunningWorkouts", returnType: CAPPluginReturnPromise)
    ]

    private let store = HKHealthStore()

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private var readTypes: Set<HKObjectType> {
        var types: Set<HKObjectType> = [HKObjectType.workoutType(), HKSeriesType.workoutRoute()]
        let ids: [HKQuantityTypeIdentifier] = [.distanceWalkingRunning, .activeEnergyBurned, .heartRate]
        for id in ids {
            if let t = HKObjectType.quantityType(forIdentifier: id) { types.insert(t) }
        }
        return types
    }

    @objc func isAvailable(_ call: CAPPluginCall) {
        call.resolve(["available": HKHealthStore.isHealthDataAvailable()])
    }

    @objc func getAuthorizationStatus(_ call: CAPPluginCall) {
        guard HKHealthStore.isHealthDataAvailable() else {
            call.resolve(["status": "unavailable"])
            return
        }
        // Apple 정책상 "읽기" 권한의 실제 허용 여부는 앱에 알려주지 않는다.
        // 참고용 상태만 돌려주고, 실제 동기화 결과로 연동 여부를 판단한다.
        let status = store.authorizationStatus(for: .workoutType())
        let label: String
        switch status {
        case .notDetermined: label = "not_determined"
        case .sharingDenied: label = "denied"
        case .sharingAuthorized: label = "authorized"
        @unknown default: label = "unknown"
        }
        call.resolve(["status": label])
    }

    @objc func requestAuthorization(_ call: CAPPluginCall) {
        guard HKHealthStore.isHealthDataAvailable() else {
            call.reject("HealthKit is not available on this device")
            return
        }
        store.requestAuthorization(toShare: [], read: readTypes) { success, error in
            if let error = error {
                call.reject("HealthKit authorization failed: \(error.localizedDescription)")
                return
            }
            call.resolve(["granted": success])
        }
    }

    /// since(ISO8601) 이후의 러닝 운동을 최신순으로 limit 개까지 읽어 반환한다.
    @objc func syncRunningWorkouts(_ call: CAPPluginCall) {
        guard HKHealthStore.isHealthDataAvailable() else {
            call.reject("HealthKit is not available on this device")
            return
        }
        let limit = min(max(call.getInt("limit") ?? 100, 1), 500)
        let sinceDate: Date = {
            if let s = call.getString("since"),
               let d = ERCHealthKitPlugin.isoFormatter.date(from: s) {
                return d
            }
            return Calendar.current.date(byAdding: .day, value: -90, to: Date()) ?? Date()
        }()

        let datePredicate = HKQuery.predicateForSamples(withStart: sinceDate, end: nil, options: .strictStartDate)
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)

        let query = HKSampleQuery(sampleType: .workoutType(), predicate: datePredicate, limit: limit, sortDescriptors: [sort]) { [weak self] _, samples, error in
            guard let self = self else {
                call.reject("plugin deallocated")
                return
            }
            if let error = error {
                call.reject("HealthKit workout query failed: \(error.localizedDescription)")
                return
            }
            let runningTypes: Set<HKWorkoutActivityType> = [.running, .trackAndField]
            let workouts = (samples as? [HKWorkout] ?? []).filter { runningTypes.contains($0.workoutActivityType) }
            if workouts.isEmpty {
                call.resolve(["workouts": []])
                return
            }

            let group = DispatchGroup()
            let lock = NSLock()
            var results: [[String: Any]] = []

            for workout in workouts {
                group.enter()
                self.serialize(workout: workout) { item in
                    lock.lock()
                    results.append(item)
                    lock.unlock()
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                call.resolve(["workouts": results])
            }
        }
        store.execute(query)
    }

    // MARK: - Serialization

    private func serialize(workout: HKWorkout, completion: @escaping ([String: Any]) -> Void) {
        let distanceMeters = workout.totalDistance?.doubleValue(for: .meter()) ?? 0
        let energyKcal = workout.totalEnergyBurned?.doubleValue(for: .kilocalorie()) ?? 0
        let durationSec = workout.duration

        queryAverageHeartRate(workout: workout) { [weak self] avgHr in
            guard let self = self else {
                completion([:])
                return
            }
            self.queryRoute(workout: workout) { route in
                let item: [String: Any] = [
                    "uuid": workout.uuid.uuidString,
                    "startDate": ERCHealthKitPlugin.isoFormatter.string(from: workout.startDate),
                    "endDate": ERCHealthKitPlugin.isoFormatter.string(from: workout.endDate),
                    "durationSec": durationSec,
                    "distanceMeters": distanceMeters,
                    "distanceKm": distanceMeters / 1000.0,
                    "activeEnergyKcal": energyKcal,
                    "averageHeartRate": avgHr,
                    "title": "Apple 건강 러닝",
                    "sourceName": workout.sourceRevision.source.name,
                    "route": route
                ]
                completion(item)
            }
        }
    }

    private func queryAverageHeartRate(workout: HKWorkout, completion: @escaping (Double) -> Void) {
        guard let heartType = HKObjectType.quantityType(forIdentifier: .heartRate) else {
            completion(0)
            return
        }
        let predicate = HKQuery.predicateForSamples(withStart: workout.startDate, end: workout.endDate, options: .strictStartDate)
        let query = HKStatisticsQuery(quantityType: heartType, quantitySamplePredicate: predicate, options: .discreteAverage) { _, stats, _ in
            let unit = HKUnit.count().unitDivided(by: .minute())
            let avg = stats?.averageQuantity()?.doubleValue(for: unit) ?? 0
            completion(avg)
        }
        store.execute(query)
    }

    /// 러닝 경로(HKWorkoutRoute)를 약 5초 간격으로 샘플링해 [lat, lon, altitude, time] 배열로 반환 (최대 600점)
    private func queryRoute(workout: HKWorkout, completion: @escaping ([[String: Any]]) -> Void) {
        let routeType = HKSeriesType.workoutRoute()
        let predicate = HKQuery.predicateForObjects(from: workout)
        let query = HKSampleQuery(sampleType: routeType, predicate: predicate, limit: 1, sortDescriptors: nil) { [weak self] _, samples, _ in
            guard let self = self, let route = samples?.first as? HKWorkoutRoute else {
                completion([])
                return
            }
            var coords: [[String: Any]] = []
            var lastEmit = Date.distantPast
            let routeQuery = HKWorkoutRouteQuery(route: route) { _, locations, done, _ in
                if let locations = locations {
                    for loc in locations {
                        if coords.count >= 600 { break }
                        if loc.timestamp.timeIntervalSince(lastEmit) < 5 { continue }
                        lastEmit = loc.timestamp
                        coords.append([
                            "lat": loc.coordinate.latitude,
                            "lon": loc.coordinate.longitude,
                            "altitude": loc.altitude,
                            "time": ERCHealthKitPlugin.isoFormatter.string(from: loc.timestamp)
                        ])
                    }
                }
                if done { completion(coords) }
            }
            self.store.execute(routeQuery)
        }
        store.execute(query)
    }
}
