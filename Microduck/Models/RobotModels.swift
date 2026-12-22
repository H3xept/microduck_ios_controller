import Foundation

/// One row of `GET /api/mobile/status` (or its stream). Every field can be missing: the
/// robot service fills them as its telemetry arrives.
struct RobotStatus: Equatable {
    var online: Bool?
    var message: String?
    var firmware: String?
    var mode: String?
    var phase: String?
    var hostname: String?
    var ip: String?
    var cpuTemp: Double?
    var cpuPercent: Double?
    var uptime: Double?
    var batteryVolts: Double?
    var hottestServo: Double?
    var servoOnline: Int?
    var servoTotal: Int?
    var servoSampleFresh: Bool?
    var imuReady: Bool?
    var physicalGamepad: Bool?
    var inputMode: String?
    var controlled: Bool?
    var motion = Motion()
    var headIMU: HeadIMU?

    struct Motion: Equatable {
        var homed: Bool?
        var policyEnabled: Bool?
        var walkModel: String?
        /// `none`, `explore`, `laser`, `person`, or nil when unreadable.
        var active: String?
        var laser: JSON = .null
        var follow: JSON = .null
    }

    init() {}

    init(_ j: JSON) {
        online = j["online"].bool
        message = j["message"].text.map(ServerText.english)
        firmware = j["firmware"].text
        mode = j["mode"].text
        phase = j["phase"].text
        hostname = j["hostname"].text
        ip = j["discovery"]["ip"].text ?? j["ips"][0].text
        cpuTemp = j["cpu_temp_c"].double
        cpuPercent = j["cpu_percent"].double
        uptime = j["uptime_s"].double
        batteryVolts = j["battery_v"].double
        hottestServo = j["hottest_servo_c"].double
        servoOnline = j["servo_online"].int
        servoTotal = j["servo_total"].int
        servoSampleFresh = j["servo_sample_fresh"].bool
        imuReady = j["imu_ready"].bool
        physicalGamepad = j["physical_gamepad"].bool
        inputMode = j["input_mode"].text
        controlled = j["controlled"].bool
        let m = j["behavior_motion"]
        motion = Motion(homed: m["homed"].bool, policyEnabled: m["policy_enabled"].bool, walkModel: m["walk_model"].text,
                        active: m["active"].text, laser: m["laser"], follow: m["follow"])
        headIMU = j["head_imu"].exists ? HeadIMU(j["head_imu"]) : nil
    }

    /// A rough charge estimate for the 2-cell pack that powers the servos (6.8 V empty, 8.4 V full).
    var batteryFraction: Double? {
        batteryVolts.map { min(max(($0 - 6.8) / 1.6, 0), 1) }
    }

    /// Expressions and most tricks need the robot standing with its walking policy on.
    var readyToAct: Bool { motion.homed == true && motion.policyEnabled == true }
}

/// The head-mounted IMU (LSM6DSV16X): orientation as a quaternion with arbitrary yaw.
struct HeadIMU: Equatable {
    var status: String
    var sensor: String?
    var hz: Double?
    var gyro: [Double]?
    var accel: [Double]?
    var quat: [Double]?
    var temperature: Double?

    init(_ j: JSON) {
        status = j["status"].text ?? "waiting"
        sensor = j["sensor"].text
        hz = j["hz"].double
        let f = j["frame"]
        gyro = f["gyro"].vector(3)
        accel = f["accel"].vector(3)
        quat = f["quat"].vector(4)
        temperature = f["temp_c"].double
    }

    /// Roll, pitch, yaw in degrees from `[w, x, y, z]`.
    var euler: (roll: Double, pitch: Double, yaw: Double)? {
        guard let q = quat else { return nil }
        let (w, x, y, z) = (q[0], q[1], q[2], q[3])
        let roll = atan2(2 * (w * x + y * z), 1 - 2 * (x * x + y * y))
        let pitch = asin(max(-1, min(1, 2 * (w * y - z * x))))
        let yaw = atan2(2 * (w * z + x * y), 1 - 2 * (y * y + z * z))
        return (roll * 180 / .pi, pitch * 180 / .pi, yaw * 180 / .pi)
    }
}

/// A trick the robot can perform with `{"action":"skill"}`.
struct Trick: Identifiable, Hashable {
    let name: String
    var id: String { name }
    var duration: Double?
    var builtIn: Bool

    var label: String { Self.labels[name]?.0 ?? name.replacingOccurrences(of: "_", with: " ").capitalized }
    var symbol: String { Self.labels[name]?.1 ?? "sparkles" }
    var requirement: String? { Self.labels[name]?.2 }

    private static let labels: [String: (String, String, String)] = [
        "roulade": ("Forward Roll", "arrow.trianglehead.clockwise", "Standing"),
        "kick_left": ("Left Kick", "figure.kickboxing", "Standing"),
        "kick_right": ("Right Kick", "figure.kickboxing", "Standing"),
        "roller_stand": ("Roller Stand-Up", "figure.skating", "Roller mode, after a fall"),
        "play_dead": ("Play Dead", "zzz", "Walk mode, standing, idle"),
        "ground_pick": ("Pick From Ground", "hand.point.down.fill", "Standing"),
        "sit_toggle": ("Sit / Stand", "chair.fill", "Sit-stand policy loaded"),
    ]
}

/// One of the robot's animated expressions (`emotion_<name>`).
struct Emotion: Identifiable, Hashable {
    let name: String
    var id: String { name }
    var skill: String
    var silentSkill: String?
    var seconds: Double?
    var staysSeated: Bool

    var label: String { Self.labels[name]?.0 ?? name.replacingOccurrences(of: "_", with: " ").capitalized }
    var emoji: String { Self.labels[name]?.1 ?? "🦆" }

    private static let labels: [String: (String, String)] = [
        "sad": ("Sad", "😢"), "devastated": ("Heartbroken", "💔"), "curious": ("Curious", "🧐"),
        "mmh": ("Thinking", "🤔"), "yes": ("Nod", "🙂"), "yes_fast": ("Fast Nod", "😄"),
        "no": ("Shake Head", "🙅"), "angry": ("Angry", "😠"), "excited": ("Excited", "🤩"),
        "laugh": ("Laugh", "😂"), "mock": ("Tease", "😜"), "defiant": ("Defiant", "😤"),
        "impatient": ("Impatient", "😒"),
    ]
}

struct SkillCatalog: Equatable {
    var tricks: [Trick] = []
    var expressions: [Emotion] = []

    init() {}

    init(_ j: JSON) {
        let skills = (j["skills"].array ?? []).compactMap { row -> Trick? in
            guard let name = row["name"].text else { return nil }
            return Trick(name: name, duration: row["duration"].double, builtIn: false)
        }
        let builtIn = (j["built_in"].array ?? []).compactMap { $0.text }.map { Trick(name: $0, duration: nil, builtIn: true) }
        tricks = skills + builtIn.filter { b in !skills.contains { $0.name == b.name } }
        expressions = (j["expressions"].array ?? []).compactMap { row in
            guard let name = row["name"].text else { return nil }
            return Emotion(name: name, skill: row["skill"].text ?? "emotion_\(name)", silentSkill: row["silent_skill"].text,
                              seconds: row["seconds"].double, staysSeated: row["stays_seated"].bool ?? false)
        }
    }
}

/// `POST /api/mobile/behavior` reply.
struct BehaviorState: Equatable {
    struct Option: Equatable {
        var available = false
        var reason: String?
        var installing = false
        var needsModel = false
    }

    var active: String?
    var explore = Option()
    var laser = Option()
    var person = Option()

    init() {}

    init(_ j: JSON) {
        active = j["active"].text
        func option(_ o: JSON) -> Option {
            Option(available: o["available"].bool ?? false, reason: o["reason"].text.map(ServerText.english),
                   installing: o["installing"].bool ?? false, needsModel: o["needs_model"].bool ?? false)
        }
        explore = option(j["explore"])
        laser = option(j["laser"])
        person = option(j["person"])
    }

    func option(_ name: String) -> Option {
        switch name {
        case "explore": explore
        case "laser": laser
        default: person
        }
    }
}

/// `POST /api/mobile/pickup` reply.
struct PickupState: Equatable {
    var available: Bool?
    var enabled: Bool?
    var active = false
    var live = false
    var applied = false
    var thresholdsSupported = false
    var pauseThreshold: Double?
    var resumeThreshold: Double?
    var message: String?

    init() {}

    init(_ j: JSON) {
        available = j["available"].bool
        enabled = j["enabled"].bool
        active = j["active"].bool ?? false
        live = j["live"].bool ?? false
        applied = j["applied"].bool ?? false
        thresholdsSupported = j["thresholds_supported"].bool ?? false
        pauseThreshold = j["pause_threshold"].double
        resumeThreshold = j["resume_threshold"].double
        message = (j["threshold_message"].text ?? j["message"].text).map(ServerText.english)
    }
}

/// `POST /api/mobile/face-light` status: the face LEDs D1-D7; D7 is the RGB fill light.
struct FaceLightState: Equatable {
    struct LED: Equatable {
        var state: String
        var color: String?
    }

    var available: Bool?
    var on = false
    var color = "white"
    var brightness = 60
    var lights: [String: LED] = [:]
    var message: String?

    static let colors = ["white", "red", "green", "yellow", "blue", "magenta", "cyan"]

    init() {}

    init(_ j: JSON) {
        available = j["available"].bool
        on = j["on"].bool ?? false
        color = j["color"].text ?? "white"
        brightness = j["brightness"].int ?? 60
        message = j["message"].text.map(ServerText.english)
        for (key, value) in j["lights"].object ?? [:] {
            lights[key] = LED(state: value["state"].text ?? "unknown", color: value["color"].text)
        }
    }
}

enum Format {
    static func quantity(_ value: Double?, _ unit: String, digits: Int = 1) -> String {
        guard let value else { return "—" }
        return value.formatted(.number.precision(.fractionLength(digits))) + " " + unit
    }

    static func uptime(_ seconds: Double?) -> String {
        guard let seconds, seconds >= 0 else { return "—" }
        let m = Int(seconds) / 60
        if m >= 60 { return "\(m / 60) h \(m % 60) min" }
        return m > 0 ? "\(m) min" : "\(Int(seconds)) s"
    }

    static func mode(_ raw: String?) -> String {
        guard let raw else { return "—" }
        return [
            "motion": "Motion", "commissioning": "Calibration", "calibration": "Calibration", "numbering": "Numbering",
            "test": "Test", "control": "In control", "setup": "Setting up", "idle": "Idle", "relaxed": "Relaxed",
            "hold": "Holding",
        ][raw] ?? raw.capitalized
    }
}
