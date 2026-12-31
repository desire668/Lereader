import Foundation

struct FanqieDevice: Codable, Equatable, Sendable {
    let deviceID: String
    let installID: String
    let channel: String
    let versionCode: String
    let versionName: String
    let deviceType: String
    let deviceBrand: String
    let language: String
    let osAPI: String
    let osVersion: String
    let resolution: String
    let dpi: String
    let hostABI: String
    let romVersion: String
    let cdid: String
    let openudid: String
    let clientudid: String
}

protocol FanqieHTTPClient: Sendable {
    func data(for request: URLRequest,
              timeout: TimeInterval) async throws -> (Data, HTTPURLResponse)
}

struct FanqieURLSessionClient: FanqieHTTPClient, @unchecked Sendable {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 25
        self.session = URLSession(configuration: configuration)
    }

    func data(for request: URLRequest,
              timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.timeoutInterval = max(1, timeout)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        return (data, http)
    }
}

protocol FanqieDeviceProviding: Sendable {
    func device() async throws -> FanqieDevice
}

actor FanqieDeviceStore: FanqieDeviceProviding {
    static let shared = FanqieDeviceStore()

    private let root: URL
    private let http: any FanqieHTTPClient
    private var cached: FanqieDevice?

    init(root: URL? = nil,
         http: any FanqieHTTPClient = FanqieURLSessionClient()) {
        if let root {
            self.root = root
        } else {
            self.root = AppPaths.applicationSupport.appendingPathComponent("Fanqie", isDirectory: true)
        }
        self.http = http
    }

    func device() async throws -> FanqieDevice {
        if let cached { return cached }
        if let loaded = loadFromDisk() {
            cached = loaded
            return loaded
        }
        let registered = try await register()
        save(registered)
        cached = registered
        return registered
    }

    private func register() async throws -> FanqieDevice {
        let now = Int64(Date().timeIntervalSince1970 * 1000) + Int64.random(in: 0..<1000)
        let cdid = UUID().uuidString
        let openudid = FanqieCrypto.randomHex(8)
        let clientudid = UUID().uuidString
        let query = [
            "ac=wifi",
            "channel=43536163a",
            "aid=1967",
            "app_name=novelapp",
            "version_code=73733",
            "version_name=7.3.7.33",
            "device_platform=android",
            "ssmix=a",
            "device_type=P30",
            "device_brand=HUAWEI",
            "language=zh",
            "os_api=31",
            "os_version=12",
            "openudid=\(openudid)",
            "manifest_version_code=73733",
            "resolution=1280*720",
            "dpi=240",
            "update_version_code=73733",
            "_rticket=\(now)",
            "cdid=\(cdid)"
        ].joined(separator: "&")
        guard let url = URL(string: "https://log.snssdk.com/service/2/device_register/?\(query)") else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let header: [String: Any] = [
            "display_name": "番茄小说",
            "update_version_code": 73733,
            "manifest_version_code": 73733,
            "aid": 1967,
            "channel": "43536163a",
            "package": "com.dragon.read",
            "app_version": "7.3.7.33",
            "version_code": 73733,
            "sdk_version": "3.7.2.cn",
            "os": "Android",
            "os_version": "12",
            "os_api": 31,
            "device_model": "P30",
            "device_brand": "HUAWEI",
            "device_manufacturer": "HUAWEI",
            "cpu_abi": "arm64-v8a",
            "density_dpi": 240,
            "resolution": "1280x720",
            "language": "zh",
            "timezone": 8,
            "access": "wifi",
            "not_request_sender": 0,
            "rom_version": "S643.217451.03386707",
            "cdid": cdid,
            "openudid": openudid,
            "clientudid": clientudid,
            "region": "CN",
            "tz_name": "Asia/Shanghai",
            "tz_offset": 28800,
            "sim_region": "cn",
            "req_id": UUID().uuidString,
            "apk_first_install_time": now - 86_400_000,
            "is_system_app": 0,
            "sdk_flavor": "china"
        ]
        let body: [String: Any] = [
            "magic_tag": "ss_app_log",
            "header": header,
            "_gen_time": now
        ]
        let bodyData: Data
        do {
            bodyData = try JSONSerialization.data(withJSONObject: body, options: [])
        } catch {
            throw ParagraphCommentAPIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = bodyData
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(
            "com.dragon.read/73733 (Linux; U; Android 12; zh_CN; P30; "
                + "Build/S643.217451.03386707;tt-ok/3.12.13.4-tiktok)",
            forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await http.data(for: request, timeout: 25)
        } catch is CancellationError {
            throw ParagraphCommentAPIError.cancelled
        } catch {
            throw ParagraphCommentAPIError.network(error.localizedDescription)
        }
        guard response.statusCode == 200 else {
            throw ParagraphCommentAPIError.httpStatus(response.statusCode)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let deviceID = Self.stringValue(object["device_id_str"]) ?? Self.stringValue(object["device_id"])
        let installID = Self.stringValue(object["install_id_str"]) ?? Self.stringValue(object["install_id"])
        guard let deviceID, !deviceID.isEmpty, let installID, !installID.isEmpty else {
            throw ParagraphCommentAPIError.network("番茄设备注册失败")
        }
        return FanqieDevice(deviceID: deviceID,
                            installID: installID,
                            channel: "43536163a",
                            versionCode: "73733",
                            versionName: "7.3.7.33",
                            deviceType: "P30",
                            deviceBrand: "HUAWEI",
                            language: "zh",
                            osAPI: "31",
                            osVersion: "12",
                            resolution: "1280*720",
                            dpi: "240",
                            hostABI: "arm64-v8a",
                            romVersion: "S643.217451.03386707",
                            cdid: cdid,
                            openudid: openudid,
                            clientudid: clientudid)
    }

    private func loadFromDisk() -> FanqieDevice? {
        let url = root.appendingPathComponent("device.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(FanqieDevice.self, from: data)
    }

    private func save(_ device: FanqieDevice) {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let url = root.appendingPathComponent("device.json")
            let data = try JSONEncoder().encode(device)
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: url.path)
        } catch {
            // 设备身份保存失败时本次仍可用，下次重新注册。
        }
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }
}

actor FanqieRequestThrottle {
    private let minimumInterval: TimeInterval
    private var nextAllowed = Date.distantPast

    init(minimumInterval: TimeInterval = 1.0) {
        self.minimumInterval = max(0, minimumInterval)
    }

    func acquire() async throws {
        let now = Date()
        let scheduled = now > nextAllowed ? now : nextAllowed
        nextAllowed = scheduled.addingTimeInterval(minimumInterval)
        let delay = scheduled.timeIntervalSince(now)
        if delay > 0 {
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }
}

actor FanqieSignedAPI {
    static let host = "api5-normal-sinfonlinec.fqnovel.com"

    private let http: any FanqieHTTPClient
    private let deviceStore: any FanqieDeviceProviding
    private let throttle: FanqieRequestThrottle

    init(http: any FanqieHTTPClient = FanqieURLSessionClient(),
         deviceStore: any FanqieDeviceProviding = FanqieDeviceStore.shared,
         minimumInterval: TimeInterval = 1.0) {
        self.http = http
        self.deviceStore = deviceStore
        self.throttle = FanqieRequestThrottle(minimumInterval: minimumInterval)
    }

    func get(path: String,
             extraQuery: [(String, String)] = [],
             timeout: TimeInterval = 20) async throws -> ParagraphCommentJSONValue {
        try await perform(method: "GET",
                          path: path,
                          extraQuery: extraQuery,
                          body: nil,
                          timeout: timeout)
    }

    func post(path: String,
              extraQuery: [(String, String)] = [],
              body: Data,
              timeout: TimeInterval = 20) async throws -> ParagraphCommentJSONValue {
        try await perform(method: "POST",
                          path: path,
                          extraQuery: extraQuery,
                          body: body,
                          timeout: timeout)
    }

    func currentDevice() async throws -> FanqieDevice {
        try await deviceStore.device()
    }

    private func perform(method: String,
                         path: String,
                         extraQuery: [(String, String)],
                         body: Data?,
                         timeout: TimeInterval) async throws -> ParagraphCommentJSONValue {
        let device = try await deviceStore.device()
        try await throttle.acquire()
        let timestampMS = Int64(Date().timeIntervalSince1970 * 1000)
        let common = FanqieRequestBuilder.commonQuery(device: device, timestampMS: timestampMS)
        let queryItems = FanqieRequestBuilder.orderedQuery(common: common, extra: extraQuery)
        let query = FanqieCrypto.encodeQuery(queryItems)
        guard let url = URL(string: "https://\(Self.host)\(path)?\(query)") else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (key, value) in FanqieRequestBuilder.unsignedHeaders(device: device,
                                                                timestampMS: timestampMS) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let khronos = timestampMS / 1000
        request.setValue(String(khronos), forHTTPHeaderField: "X-Khronos")
        request.setValue(FanqieCrypto.encryptLadon(khronos: khronos),
                         forHTTPHeaderField: "X-Ladon")
        request.setValue(FanqieCrypto.encryptLadon(khronos: khronos),
                         forHTTPHeaderField: "X-Helios")
        request.setValue(
            FanqieCrypto.encryptArgus(query: query,
                                      timestamp: khronos,
                                      deviceID: device.deviceID,
                                      versionName: device.versionName,
                                      deviceType: device.deviceType,
                                      osVersion: device.osVersion),
            forHTTPHeaderField: "X-Argus")
        request.setValue(String(timestampMS), forHTTPHeaderField: "X-Ss-Req-Ticket")

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await http.data(for: request, timeout: timeout)
        } catch is CancellationError {
            throw ParagraphCommentAPIError.cancelled
        } catch let error as URLError where error.code == .timedOut {
            throw ParagraphCommentAPIError.timeout
        } catch {
            throw ParagraphCommentAPIError.network(error.localizedDescription)
        }
        guard response.statusCode == 200 else {
            throw ParagraphCommentAPIError.httpStatus(response.statusCode)
        }
        guard !data.isEmpty else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let value: ParagraphCommentJSONValue
        do {
            value = try JSONDecoder().decode(ParagraphCommentJSONValue.self, from: data)
        } catch {
            throw ParagraphCommentAPIError.invalidResponse
        }
        if let code = value["code"]?.fanqieInt, code != 0 {
            throw ParagraphCommentAPIError.api(code: code,
                                               message: value["message"]?.fanqieString ?? "")
        }
        return value
    }
}

enum FanqieRequestBuilder {
    static let queryOrder = [
        "iid", "device_id", "ac", "channel", "aid", "app_name", "version_code",
        "version_name", "device_platform", "os", "ssmix", "device_type", "device_brand",
        "language", "os_api", "os_version", "manifest_version_code", "resolution",
        "dpi", "update_version_code", "_rticket", "host_abi", "cdid", "openudid",
        "item_ids", "key_register_ts", "book_id", "req_type"
    ]

    static func commonQuery(device: FanqieDevice,
                            timestampMS: Int64) -> [(String, String)] {
        [
            ("iid", device.installID),
            ("device_id", device.deviceID),
            ("ac", "wifi"),
            ("channel", device.channel),
            ("aid", "1967"),
            ("app_name", "novelapp"),
            ("version_code", device.versionCode),
            ("version_name", device.versionName),
            ("device_platform", "android"),
            ("os", "android"),
            ("ssmix", "a"),
            ("device_type", device.deviceType),
            ("device_brand", device.deviceBrand),
            ("language", device.language),
            ("os_api", device.osAPI),
            ("os_version", device.osVersion),
            ("manifest_version_code", device.versionCode),
            ("resolution", device.resolution),
            ("dpi", device.dpi),
            ("update_version_code", device.versionCode),
            ("_rticket", String(timestampMS)),
            ("host_abi", device.hostABI),
            ("cdid", device.cdid),
            ("openudid", device.openudid)
        ]
    }

    static func orderedQuery(common: [(String, String)],
                             extra: [(String, String)]) -> [(String, String)] {
        var commonMap: [String: String] = [:]
        var commonOrder: [String] = []
        for (key, value) in common {
            if commonMap[key] == nil { commonOrder.append(key) }
            commonMap[key] = value
        }
        var extraMap: [String: String] = [:]
        var extraOrder: [String] = []
        for (key, value) in extra {
            if commonMap[key] == nil, extraMap[key] == nil { extraOrder.append(key) }
            extraMap[key] = value
        }
        var result: [(String, String)] = []
        var seen = Set<String>()
        for key in queryOrder {
            if let value = extraMap[key] ?? commonMap[key] {
                result.append((key, value))
                seen.insert(key)
            }
        }
        for key in commonOrder where seen.insert(key).inserted {
            if let value = commonMap[key] { result.append((key, value)) }
        }
        for key in extraOrder where seen.insert(key).inserted {
            if let value = extraMap[key] { result.append((key, value)) }
        }
        return result
    }

    static func unsignedHeaders(device: FanqieDevice,
                                timestampMS: Int64) -> [String: String] {
        let rom = device.romVersion.split(separator: "+").first.map(String.init) ?? device.romVersion
        let userAgent = "com.dragon.read.oversea.gp/\(device.versionCode) "
            + "(Linux; U; Android \(device.osVersion); zh_CN; \(device.deviceType); "
            + "Build/\(rom);tt-ok/3.12.13.4-tiktok)"
        let random = FanqieCrypto.randomHex(4)
        return [
            "User-Agent": userAgent,
            "Accept": "application/json; charset=utf-8,application/x-protobuf",
            "Accept-Encoding": "identity",
            "sdk-version": "2",
            "passport-sdk-version": "50564",
            "lc": "101",
            "x-tt-store-region": "cn-zj",
            "x-tt-store-region-src": "did",
            "x-vc-bdturing-sdk-version": "3.7.2.cn",
            "x-xs-from-web": "0",
            "X-Ss-Req-Ticket": String(timestampMS),
            "x-reading-request": "\(timestampMS)-\(random)",
            "Cookie": "store-region=cn-zj; store-region-src=did; install_id=\(device.installID)"
        ]
    }
}

extension ParagraphCommentJSONValue {
    subscript(key: String) -> ParagraphCommentJSONValue? {
        guard case .object(let object) = self else { return nil }
        return object[key]
    }

    var fanqieString: String? {
        switch self {
        case .string(let value): return value
        case .number(let value):
            return value.rounded() == value ? String(Int64(value)) : String(value)
        case .bool(let value): return value ? "true" : "false"
        default: return nil
        }
    }

    var fanqieInt: Int? {
        switch self {
        case .number(let value): return Int(value)
        case .string(let value):
            return Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
        case .bool(let value): return value ? 1 : 0
        default: return nil
        }
    }

    var fanqieBool: Bool? {
        switch self {
        case .bool(let value): return value
        case .number(let value): return value != 0
        case .string(let value):
            switch value.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        default: return nil
        }
    }

    var fanqieArray: [ParagraphCommentJSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var fanqieObject: [String: ParagraphCommentJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}
