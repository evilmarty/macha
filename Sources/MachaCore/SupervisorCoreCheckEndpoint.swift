import Foundation

struct SupervisorCoreCheckEndpoint: Sendable {
    let check: SupervisorHTTPTransport.Handler
    let report: @Sendable (String) -> Void

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        guard request.target == "/core/check" || request.target == "/homeassistant/check",
              request.range == nil, request.upload == nil,
              request.body.isEmpty || emptyObject else {
            return .error(400, "Invalid Core configuration check request")
        }
        report("Core configuration check requested.")
        let result = await check(SupervisorHTTPRequest(method: "POST", target: "/api/config/core/check_config",
                                                       range: nil, body: Data()))
        guard result.status == 200, case .data(let data) = result.body,
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = value["result"] as? String, ["valid", "invalid"].contains(status) else {
            report("Core configuration check failed.")
            return .error(502, "Unable to check Home Assistant configuration")
        }
        guard status == "valid" else {
            report("Core configuration check failed.")
            let message: String
            if let errors = value["errors"] as? String,
               !errors.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                message = errors
            } else {
                message = "Home Assistant configuration is invalid"
            }
            return .error(400, message)
        }
        report("Core configuration check completed.")
        return SupervisorHTTPResponse(status: 200, contentType: "application/json",
                                      body: Data(#"{"result":"ok","data":{}}"#.utf8))
    }
}
