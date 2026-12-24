import Foundation

/// A small stand-in for GitHub's GraphQL endpoint over in-memory repos, answering the three list
/// shapes the refresh uses the way GitHub does: the aliased fingerprint batch (`r{i}` with
/// `$o{i}/$n{i}/$c{i}`, 100 per page, null for an unknown repo), the by-id pass (`nodes(ids:)`, null
/// for an unknown id), and the full per-repo list (`$owner/$repo/$cursor`, 50 per page). It records
/// every request, the bytes it served, and how many requests were in flight at once. Installed as
/// `StubURLProtocol.handler`; the handler runs on URLSession's loading threads, hence the lock.
final class FakeGitHubGraphQL: @unchecked Sendable {
    struct Item {
        let id: String
        let number: Int
        let isPullRequest: Bool
        var updatedAt: String
        var body: String
        var title = "An item title of ordinary length"
    }

    struct Request {
        let query: String
        let variables: [String: Any]
    }

    private let lock = NSLock()
    private var reposByKey: [String: [Item]] = [:]
    /// Repos that turn inaccessible after their first page: a page asked for with a cursor is null.
    private var nullAfterFirstPage: Set<String> = []
    /// Ids the by-id pass answers null for (deleted or hidden since the list was read).
    private var hiddenFromNodes: Set<String> = []
    private var log: [Request] = []
    private var served = 0
    private var running = 0
    private var peak = 0
    /// How long each response takes, so concurrent requests overlap measurably.
    var latency: TimeInterval = 0

    var requests: [Request] { lock.lock(); defer { lock.unlock() }; return log }
    var bytesServed: Int { lock.lock(); defer { lock.unlock() }; return served }
    var maxInFlight: Int { lock.lock(); defer { lock.unlock() }; return peak }

    func setItems(_ items: [Item], repo: String) {
        lock.lock(); defer { lock.unlock() }
        reposByKey[repo] = items
    }

    func makeInaccessibleAfterFirstPage(_ repo: String) {
        lock.lock(); defer { lock.unlock() }
        nullAfterFirstPage.insert(repo)
    }

    func hideFromNodes(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        hiddenFromNodes.insert(id)
    }

    func resetCounters() {
        lock.lock(); defer { lock.unlock() }
        log = []; served = 0; peak = 0
    }

    func handle(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let body = try JSONSerialization.jsonObject(with: Self.bodyData(request) ?? Data()) as? [String: Any] ?? [:]
        let parsed = Request(query: body["query"] as? String ?? "", variables: body["variables"] as? [String: Any] ?? [:])
        lock.lock()
        log.append(parsed)
        running += 1
        peak = max(peak, running)
        lock.unlock()
        if latency > 0 { Thread.sleep(forTimeInterval: latency) }

        let data = try JSONSerialization.data(withJSONObject: ["data": answer(parsed)])
        lock.lock()
        running -= 1
        served += data.count
        lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        return (response, data)
    }

    // MARK: Answers

    private func answer(_ request: Request) -> Any {
        if request.query.contains("nodes(ids:") { return nodesAnswer(request.variables) }
        if request.query.contains("r0: repository") { return fingerprintAnswer(request) }
        return fullListAnswer(request)
    }

    private func items(of repo: String) -> [Item]? {
        lock.lock(); defer { lock.unlock() }
        return reposByKey[repo]
    }

    private func fingerprintAnswer(_ request: Request) -> [String: Any] {
        let isIssue = !request.query.contains("pullRequests(")
        var result: [String: Any] = [:]
        var alias = 0
        while let owner = request.variables["o\(alias)"] as? String, let name = request.variables["n\(alias)"] as? String {
            let cursor = request.variables["c\(alias)"] as? String
            if let all = items(of: "\(owner)/\(name)"), !(cursor != nil && goesNull("\(owner)/\(name)")) {
                let (page, pageInfo) = Self.page(all.filter { $0.isPullRequest != isIssue }, after: cursor, size: 100)
                let nodes = page.map { item -> [String: Any] in
                    var node: [String: Any] = ["id": item.id, "updatedAt": item.updatedAt]
                    if isIssue {
                        node["parent"] = NSNull()
                        node["issueDependenciesSummary"] = ["totalBlockedBy": 0]
                    }
                    return node
                }
                result["r\(alias)"] = [isIssue ? "issues" : "pullRequests": ["pageInfo": pageInfo, "nodes": nodes]]
            } else {
                result["r\(alias)"] = NSNull()
            }
            alias += 1
        }
        return result
    }

    private func goesNull(_ repo: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return nullAfterFirstPage.contains(repo)
    }

    private func nodesAnswer(_ variables: [String: Any]) -> [String: Any] {
        let ids = variables["ids"] as? [String] ?? []
        lock.lock()
        let all = reposByKey.flatMap { repo, items in items.map { (repo, $0) } }
        let hidden = hiddenFromNodes
        lock.unlock()
        let nodes: [Any] = ids.map { id in
            guard !hidden.contains(id), let (repo, item) = all.first(where: { $0.1.id == id }) else { return NSNull() }
            var node = Self.fullNode(item)
            node["__typename"] = item.isPullRequest ? "PullRequest" : "Issue"
            node["repository"] = ["nameWithOwner": repo]
            return node
        }
        return ["nodes": nodes]
    }

    private func fullListAnswer(_ request: Request) -> Any {
        let owner = request.variables["owner"] as? String ?? ""
        let name = request.variables["repo"] as? String ?? ""
        let isIssue = !request.query.contains("pullRequests(")
        guard let all = items(of: "\(owner)/\(name)") else { return ["repository": NSNull()] }
        let (page, pageInfo) = Self.page(all.filter { $0.isPullRequest != isIssue },
                                         after: request.variables["cursor"] as? String, size: 50)
        return ["repository": [isIssue ? "issues" : "pullRequests": ["pageInfo": pageInfo, "nodes": page.map(Self.fullNode)]]]
    }

    /// Every field the full list and by-id queries select, shaped like GitHub's JSON.
    private static func fullNode(_ item: Item) -> [String: Any] {
        var node: [String: Any] = [
            "id": item.id, "number": item.number, "title": item.title, "body": item.body,
            "createdAt": "2026-06-01T10:00:00Z", "updatedAt": item.updatedAt, "state": "OPEN",
            "author": ["login": "maya", "avatarUrl": "https://avatars.githubusercontent.com/u/1?v=4"],
            "labels": ["nodes": [["name": "bug", "color": "d73a4a"], ["name": "p2", "color": "fbca04"]]],
            "assignees": ["nodes": [["login": "alex", "avatarUrl": "https://avatars.githubusercontent.com/u/2?v=4"]]],
            "milestone": ["title": "v2.0"],
        ]
        if item.isPullRequest {
            node["isDraft"] = false
            node["additions"] = 120
            node["deletions"] = 30
            node["headRefName"] = "feature/item-\(item.number)"
        } else {
            node["parent"] = NSNull()
            node["issueDependenciesSummary"] = ["totalBlockedBy": 0]
            node["blockedBy"] = ["nodes": [Any]()]
        }
        return node
    }

    /// One page of `items` after cursor `after` ("offset:N"), with GitHub-shaped `pageInfo`.
    private static func page(_ items: [Item], after: String?, size: Int) -> ([Item], [String: Any]) {
        let start = after.flatMap { Int($0.replacingOccurrences(of: "offset:", with: "")) } ?? 0
        let end = min(start + size, items.count)
        let slice = start < end ? Array(items[start..<end]) : []
        let hasNext = end < items.count
        return (slice, ["hasNextPage": hasNext, "endCursor": hasNext ? "offset:\(end)" : NSNull()])
    }

    /// The request body URLSession hands a `URLProtocol` (often moved into a stream).
    private static func bodyData(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

/// Like `StubURLProtocol`, but answers each request off the loading thread, so requests the client
/// sends together really overlap and `FakeGitHubGraphQL.maxInFlight` sees its concurrency.
final class ConcurrentStubURLProtocol: URLProtocol {
    static var server: FakeGitHubGraphQL?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let server = Self.server else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let request = self.request
        DispatchQueue.global().async {
            do {
                let (response, data) = try server.handle(request)
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}
}
