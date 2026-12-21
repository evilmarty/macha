import Foundation

enum SupervisorMultipartError: Error {
    case invalidBoundary
    case malformed
    case headersTooLarge
    case archiveTooLarge
}

struct SupervisorMultipartDecoder {
    private enum State {
        case start, headers, body, done
    }

    private let opening: Data
    private let delimiter: Data
    private let maximumArchiveBytes: Int64
    private var state: State = .start
    private var buffer = Data()
    private var emitted: Int64 = 0

    static func boundary(from contentType: String) throws -> String {
        let fields = contentType.split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard fields.first?.lowercased() == "multipart/form-data" else {
            throw SupervisorMultipartError.invalidBoundary
        }
        let boundaryFields = fields.dropFirst().filter { $0.lowercased().hasPrefix("boundary=") }
        guard boundaryFields.count == 1, let field = boundaryFields.first else {
            throw SupervisorMultipartError.invalidBoundary
        }
        var value = String(field.dropFirst("boundary=".count))
        if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        _ = try SupervisorMultipartDecoder(boundary: value, maximumArchiveBytes: 1)
        return value
    }

    init(boundary: String, maximumArchiveBytes: Int64) throws {
        let bytes = Array(boundary.utf8)
        let allowed = Array("'()+_,-./:=?".utf8)
        guard !bytes.isEmpty, bytes.count <= 70, maximumArchiveBytes > 0,
            bytes.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0)
                    || (97...122).contains($0) || allowed.contains($0)
            })
        else { throw SupervisorMultipartError.invalidBoundary }
        opening = Data("--\(boundary)\r\n".utf8)
        delimiter = Data("\r\n--\(boundary)".utf8)
        self.maximumArchiveBytes = maximumArchiveBytes
    }

    mutating func append(_ bytes: Data) throws -> [Data] {
        guard state != .done || bytes.isEmpty else { throw SupervisorMultipartError.malformed }
        buffer.append(bytes)
        var result: [Data] = []
        while true {
            switch state {
            case .start:
                guard buffer.count >= opening.count else {
                    guard opening.starts(with: buffer) else { throw SupervisorMultipartError.malformed }
                    return result
                }
                guard buffer.starts(with: opening) else { throw SupervisorMultipartError.malformed }
                buffer.removeFirst(opening.count)
                state = .headers
            case .headers:
                let end = Data("\r\n\r\n".utf8)
                guard let range = buffer.range(of: end) else {
                    guard buffer.count <= 8192 else { throw SupervisorMultipartError.headersTooLarge }
                    return result
                }
                guard buffer.distance(from: buffer.startIndex, to: range.lowerBound) <= 8192,
                    let headers = String(data: buffer[..<range.lowerBound], encoding: .utf8)
                else {
                    throw SupervisorMultipartError.headersTooLarge
                }
                try Self.validateHeaders(headers)
                buffer.removeSubrange(..<range.upperBound)
                state = .body
            case .body:
                guard let range = buffer.range(of: delimiter) else {
                    let count = max(0, buffer.count - delimiter.count - 3)
                    if count > 0 { try emit(count, into: &result) }
                    return result
                }
                let preceding = buffer.distance(from: buffer.startIndex, to: range.lowerBound)
                if preceding > 0 {
                    try emit(preceding, into: &result)
                    continue
                }
                guard buffer.count >= delimiter.count + 2 else { return result }
                let suffixStart = buffer.index(buffer.startIndex, offsetBy: delimiter.count)
                let suffix = buffer[suffixStart...].prefix(2)
                if suffix.elementsEqual(Data("--".utf8)) {
                    guard buffer.count >= delimiter.count + 4 else { return result }
                    let ending = buffer.dropFirst(delimiter.count + 2).prefix(2)
                    guard ending.elementsEqual(Data("\r\n".utf8)) else {
                        throw SupervisorMultipartError.malformed
                    }
                    buffer.removeFirst(delimiter.count + 4)
                    guard buffer.isEmpty else { throw SupervisorMultipartError.malformed }
                    state = .done
                } else if suffix.elementsEqual(Data("\r\n".utf8)) {
                    throw SupervisorMultipartError.malformed
                } else {
                    try emit(1, into: &result)
                }
            case .done:
                guard buffer.isEmpty else { throw SupervisorMultipartError.malformed }
                return result
            }
        }
    }

    mutating func finish() throws -> [Data] {
        let output = try append(Data())
        guard state == .done, emitted > 0 else { throw SupervisorMultipartError.malformed }
        return output
    }

    private mutating func emit(_ count: Int, into output: inout [Data]) throws {
        guard Int64(count) <= maximumArchiveBytes - emitted else {
            throw SupervisorMultipartError.archiveTooLarge
        }
        output.append(Data(buffer.prefix(count)))
        buffer.removeFirst(count)
        emitted += Int64(count)
    }

    private static func validateHeaders(_ text: String) throws {
        var fields: [String: String] = [:]
        for line in text.components(separatedBy: "\r\n") {
            guard let separator = line.firstIndex(of: ":"), separator != line.startIndex else {
                throw SupervisorMultipartError.malformed
            }
            let name = String(line[..<separator]).lowercased()
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard
                name.utf8.allSatisfy({
                    (97...122).contains($0) || (48...57).contains($0) || $0 == 45
                }), fields[name] == nil, !value.contains("\r"), !value.contains("\n")
            else {
                throw SupervisorMultipartError.malformed
            }
            fields[name] = value
        }
        guard let disposition = fields["content-disposition"]?.lowercased() else {
            throw SupervisorMultipartError.malformed
        }
        let parameters = disposition.split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let names = parameters.dropFirst().filter { $0.hasPrefix("name=") && $0.count > 5 }
        guard parameters.first == "form-data", names.count == 1,
            fields["content-encoding"] == nil, fields["content-transfer-encoding"] == nil,
            fields["content-length"] == nil,
            !(fields["content-type"]?.lowercased().hasPrefix("multipart/") ?? false)
        else {
            throw SupervisorMultipartError.malformed
        }
    }
}
