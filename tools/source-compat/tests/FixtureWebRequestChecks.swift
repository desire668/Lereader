import CoreFoundation
import Foundation
import JavaScriptCore

func normalizedQuery(_ value: Any?) -> [String: [String]] {
    guard let dictionary = value as? [String: Any] else { return [:] }
    return dictionary.reduce(into: [:]) { result, entry in
        if let values = entry.value as? [String] {
            result[entry.key] = values
        } else if let values = entry.value as? [Any] {
            result[entry.key] = values.map { "\($0)" }
        } else {
            result[entry.key] = ["\(entry.value)"]
        }
    }
}

func queryText(_ query: [String: [String]]) -> String {
    normalizedJSONText(query)
}

func runRequestSpec(fixtureCase: FixtureCase,
                            root: URL,
                            report: FixtureReport) throws {
    let raw = try loadString(fixtureCase.input, root: root)
    let expected = fixtureCase.expected
    let keyword = expected["keyword"] as? String
    let page = (expected["page"] as? NSNumber)?.intValue ?? 1
    let source = makeFixtureSource(baseURL: expected["url"] as? String ?? "https://fixture.example")
    guard let parsed = LegadoRequestSpec.objectSpec(from: raw) else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "objectSpec",
                    error: "nil")
        return
    }
    let spec = parsed.expanded(keyword: keyword, page: page, source: source)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "url",
                 actual: spec.url,
                 expected: expected["url"] as? String ?? "")
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "method",
                 actual: spec.method,
                 expected: expected["method"] as? String ?? "")
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "charset",
                 actual: spec.charset ?? "",
                 expected: expected["charset"] as? String ?? "")
    let expectedHeaders = expected["headers"] as? [String: String] ?? [:]
    for (name, value) in expectedHeaders.sorted(by: { $0.key < $1.key }) {
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "headers.\(name)",
                     actual: spec.headers[name] ?? "",
                     expected: value)
    }
    if let expectedBody = expected["bodyJSON"] {
        let parsedBody = spec.body.flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8),
                                              options: [.fragmentsAllowed])
        }
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "bodyJSON",
                     actual: parsedBody.map(normalizedJSONText) ?? "invalid-json",
                     expected: normalizedJSONText(expectedBody))
    }
}

func runRequestTransport(fixtureCase: FixtureCase,
                                 root: URL,
                                 mockBase: String?,
                                 report: FixtureReport) async throws {
    guard let mockBase, !mockBase.isEmpty else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "mockServer",
                    error: "M21_MOCK_URL 未设置")
        return
    }
    let expected = fixtureCase.expected
    let keyword = expected["keyword"] as? String
    let page = (expected["page"] as? NSNumber)?.intValue ?? 1
    let raw = try loadString(fixtureCase.input, root: root)
    let source = makeFixtureSource(baseURL: mockBase)
    let spec = LegadoRequestSpec.parse(raw)
        .expanded(keyword: keyword, page: page, source: source)
    guard spec.url.hasPrefix(mockBase) else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "requestURL",
                    error: "模板未指向本地 mock：\(spec.url)")
        return
    }

    let cookieDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("m21-cookies-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: cookieDirectory,
                                            withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: cookieDirectory) }
    let cookieStore = BookSourceCookieStore(directory: cookieDirectory)
    let network = BookSourceNetwork(cookieStore: cookieStore)
    let response = try await network.fetch(urlString: spec.url,
                                           method: spec.method,
                                           body: spec.body,
                                           headers: spec.headers,
                                           charset: spec.charset,
                                           timeout: 5,
                                           retry: 0,
                                           cookieScope: source.cookieScope)
    if let expectedResponseText = expected["responseText"] as? String {
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "responseText",
                     actual: response.text,
                     expected: expectedResponseText)
        return
    }

    guard let echoed = try JSONSerialization.jsonObject(with: response.data) as? [String: Any] else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "echoJSON",
                    error: response.text)
        return
    }
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "network.method",
                 actual: echoed["method"] as? String ?? "",
                 expected: expected["method"] as? String ?? "")
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "network.path",
                 actual: echoed["path"] as? String ?? "",
                 expected: expected["path"] as? String ?? "")
    if let expectedQuery = expected["query"] as? [String: Any] {
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "network.query",
                     actual: queryText(normalizedQuery(echoed["query"])),
                     expected: queryText(normalizedQuery(expectedQuery)))
    }
    if let expectedBody = expected["body"] as? String {
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "network.body",
                     actual: echoed["body"] as? String ?? "",
                     expected: expectedBody)
    }
    if let expectedBody = expected["bodyJSON"] {
        let parsedBody = (echoed["body"] as? String).flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8),
                                              options: [.fragmentsAllowed])
        }
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "network.bodyJSON",
                     actual: parsedBody.map(normalizedJSONText) ?? "invalid-json",
                     expected: normalizedJSONText(expectedBody))
    }
    let actualHeaders = echoed["headers"] as? [String: String] ?? [:]
    let expectedHeaders = expected["headers"] as? [String: String] ?? [:]
    for (name, value) in expectedHeaders.sorted(by: { $0.key < $1.key }) {
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "network.headers.\(name.lowercased())",
                     actual: actualHeaders[name.lowercased()] ?? "",
                     expected: value)
    }
}

func makeDOMStub(textBySelector: [String: String],
                         title: String,
                         cookie: String,
                         outerHTML: String) -> String {
    let selectorJSON = normalizedJSONText(textBySelector)
    let titleLiteral = jsStringLiteral(title)
    let cookieLiteral = jsStringLiteral(cookie)
    let htmlLiteral = jsStringLiteral(outerHTML)
    return """
    (function () {
      var textMap = \(selectorJSON);
      var title = \(titleLiteral);
      var cookie = \(cookieLiteral);
      var outer = \(htmlLiteral);
      function makeNode(selector) {
        return {
          textContent: textMap[selector] || '',
          getAttribute: function (name) { return name === 'data-selector' ? selector : null; },
          querySelectorAll: function () { return []; },
          querySelector: function () { return null; },
          childNodes: []
        };
      }
      function makeHolder() {
        var holder = { _html: '' };
        holder.querySelectorAll = function () { return []; };
        holder.querySelector = function () { return null; };
        holder.getAttribute = function () { return null; };
        holder.childNodes = [];
        Object.defineProperty(holder, 'innerHTML', {
          get: function () { return holder._html; },
          set: function (value) { holder._html = String(value); }
        });
        Object.defineProperty(holder, 'textContent', {
          get: function () { return holder._html.replace(/<[^>]*>/g, ''); }
        });
        return holder;
      }
      globalThis.document = {
        title: title,
        cookie: cookie,
        textContent: '',
        documentElement: { outerHTML: outer },
        querySelectorAll: function (selector) {
          return Object.prototype.hasOwnProperty.call(textMap, selector)
            ? [makeNode(selector)] : [];
        },
        querySelector: function (selector) {
          return Object.prototype.hasOwnProperty.call(textMap, selector)
            ? makeNode(selector) : null;
        },
        createElement: function () { return makeHolder(); },
        getElementsByTagName: function () { return []; }
      };
    })();
    """
}

func jsStringLiteral(_ value: String) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value,
                                                 options: [.fragmentsAllowed]),
          let text = String(data: data, encoding: .utf8) else {
        return "\"\""
    }
    return text
}

func evaluateWebEnvelope(context: JSContext,
                                 script: String) -> [String: Any]? {
    context.evaluateScript(script)
    if let exception = context.exception {
        return ["__exception": exception.toString() ?? "unknown"]
    }
    guard let sinkJSON = context.objectForKeyedSubscript("__m21SinkValue")?.toString(),
          let data = sinkJSON.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    context.setObject("", forKeyedSubscript: "__m21SinkValue" as NSString)
    return object
}

func runWebScript(fixtureCase: FixtureCase,
                          root: URL,
                          report: FixtureReport) throws {
    let html = try loadString(fixtureCase.input, root: root)
    let expected = fixtureCase.expected
    let source = makeFixtureSource(baseURL: "https://fixture.example")
    let ruleContext = LegadoRuleContext(source: source,
                                        baseURL: URL(string: "https://fixture.example/page"))
    let document = HTMLDocument.parse(html)
    guard let userRule = expected["userRule"] as? String else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "userRule",
                    error: "missing")
        return
    }
    let userCode = LegadoRuleEngine.value(userRule, in: document, context: ruleContext)
    let actualTitle = LegadoRuleEngine.firstValue("tag.title@text",
                                                  in: document,
                                                  context: ruleContext)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "documentTitle",
                 actual: actualTitle,
                 expected: expected["documentTitle"] as? String ?? "")

    var textBySelector: [String: String] = [:]
    for selector in (expected["domSelectors"] as? [String]) ?? [] {
        textBySelector[selector] = LegadoRuleEngine.firstValue("\(selector)@text",
                                                                in: document,
                                                                context: ruleContext)
    }
    let documentCookie = expected["documentCookie"] as? String ?? ""
    let domStub = makeDOMStub(textBySelector: textBySelector,
                              title: actualTitle,
                              cookie: documentCookie,
                              outerHTML: html)

    var cookies: [WebCookie] = []
    if let setCookie = expected["setCookie"] as? String {
        let cookieURL = URL(string: expected["cookieURL"] as? String
                            ?? "https://fixture.example/")!
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        cookies = WebCookieJar.parseSetCookie(setCookie, url: cookieURL, now: now)
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "cookie.count",
                     actual: "\(cookies.count)",
                     expected: "1")
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "cookie.header",
                     actual: WebCookieJar.header(for: cookieURL, cookies: cookies, now: now),
                     expected: "sid=fixture-session")
    }

    let js = JSContext()!
    let sinkBox = WebSinkBox()
    let sink: @convention(block) (String) -> Void = { value in
        sinkBox.json = value
        sinkBox.count += 1
        js.setObject(value, forKeyedSubscript: "__m21SinkValue" as NSString)
    }
    js.setObject(sink, forKeyedSubscript: "__srSink" as NSString)
    js.evaluateScript(domStub)
    js.evaluateScript("globalThis.__m21SinkValue = '';")

    let variables = expected["variables"] as? [String: String] ?? [:]
    let bootstrap = WebContextScript.bootstrap(
        pageURL: "https://fixture.example/page",
        round: 1,
        sourceKey: "https://fixture.example",
        sourceName: "M21 Fixture Source",
        variables: variables,
        cookies: cookies,
        cache: [:])
    let script = WebContextScript.wrapper(bootstrap: bootstrap, userCode: userCode)
    guard let envelopeJSON = evaluateWebEnvelope(context: js, script: script),
          let envelope = WebBridgeProtocol.decodeEnvelope(envelopeJSON) else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "webEnvelope",
                    error: js.exception?.toString() ?? "empty")
        return
    }
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "webEnvelope.error",
                 actual: envelope.error ?? "",
                 expected: "")
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "webEnvelope.pendingCount",
                 actual: "\(envelope.pending.count)",
                 expected: "\((expected["pendingCount"] as? NSNumber)?.intValue ?? -1)")

    if let replay = expected["replay"] as? [String: Any] {
        let kind = WebBridgeRequest.Kind(rawValue: replay["kind"] as? String ?? "ajax") ?? .ajax
        let raw = replay["raw"] as? String ?? ""
        let request = WebBridgeRequest(kind: kind, raw: raw)
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "replay.pending.kind",
                     actual: envelope.pending.first?.kind.rawValue ?? "",
                     expected: kind.rawValue)
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "replay.pending.raw",
                     actual: envelope.pending.first?.raw ?? "",
                     expected: raw)
        let response = WebBridgeResponse(code: (replay["code"] as? NSNumber)?.intValue ?? 0,
                                         body: replay["body"] as? String ?? "")
        let firstPlan = WebReplayPlanner.step(pending: envelope.pending,
                                              cache: [:],
                                              round: 1)
        let firstPlanCount: Int
        if case .fetch(let requests) = firstPlan {
            firstPlanCount = requests.count
        } else {
            firstPlanCount = -1
        }
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "replay.firstPlan",
                     actual: "\(firstPlanCount)",
                     expected: "1")
        let cache = [request.cacheKey: response]
        let secondPlan = WebReplayPlanner.step(pending: envelope.pending,
                                               cache: cache,
                                               round: 2)
        let secondPlanFinished: Bool
        if case .finished = secondPlan {
            secondPlanFinished = true
        } else {
            secondPlanFinished = false
        }
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "replay.secondPlan",
                     actual: "\(secondPlanFinished)",
                     expected: "true")
        let replayBootstrap = WebContextScript.bootstrap(
            pageURL: "https://fixture.example/page",
            round: 2,
            sourceKey: "https://fixture.example",
            sourceName: "M21 Fixture Source",
            variables: variables,
            cookies: cookies,
            cache: cache)
        let replayScript = WebContextScript.wrapper(bootstrap: replayBootstrap, userCode: userCode)
        guard let replayJSON = evaluateWebEnvelope(context: js, script: replayScript),
              let replayed = WebBridgeProtocol.decodeEnvelope(replayJSON) else {
            report.fail(sampleID: fixtureCase.id,
                        group: fixtureCase.group,
                        stage: fixtureCase.stage,
                        assertion: "replayedEnvelope",
                        error: js.exception?.toString() ?? "empty")
            return
        }
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "replayedEnvelope.pendingCount",
                     actual: "\(replayed.pending.count)",
                     expected: "0")
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "value",
                     actual: replayed.text,
                     expected: expected["value"] as? String ?? "")
    } else {
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "value",
                     actual: envelope.text,
                     expected: expected["value"] as? String ?? "")
    }

    if let timeout = expected["timeout"] as? [String: Any] {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var callbackCount = 0
        let registry = WebPendingBridgeCalls()
        let deadline = WebBridgeDeadline(
            startedAt: now,
            timeout: timeout["timeoutSeconds"] as? TimeInterval ?? 10)
        _ = registry.register(id: "fixture-timeout", deadline: deadline) { _ in
            callbackCount += 1
        }
        let elapsed = timeout["elapsedSeconds"] as? TimeInterval ?? 11
        let expired = registry.expire(at: now.addingTimeInterval(elapsed))
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "timeout.expiredCount",
                     actual: "\(expired.count)",
                     expected: "\((timeout["expiredCount"] as? NSNumber)?.intValue ?? 1)")
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "timeout.callbackCount",
                     actual: "\(callbackCount)",
                     expected: "1")
        let exhaustedPlan = WebReplayPlanner.step(pending: envelope.pending,
                                                  cache: [:],
                                                  round: WebReplayPlanner.maxRounds)
        let exhausted: Bool
        if case .exhausted = exhaustedPlan {
            exhausted = true
        } else {
            exhausted = false
        }
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "timeout.plannerExhausted",
                     actual: "\(exhausted)",
                     expected: "\((timeout["plannerExhausted"] as? Bool) ?? true)")
    }
}

