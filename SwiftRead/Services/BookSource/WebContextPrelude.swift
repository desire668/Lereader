import Foundation

/// 注入网页上下文的「页面侧垫片」与执行信封构造。
///
/// 为什么需要垫片：阅读 3.0 / 阅读 Max 的书源脚本在网页上下文里依然会调用
/// `java.ajax` / `java.getString` / `java.getCookie` / `java.put` 这些**宿主 API**，
/// 它们不是浏览器提供的。WKWebView 里只注入 `document` 是无意义的——
/// 脚本第一行就会 `ReferenceError: java is not defined`。
///
/// 同步语义怎么保证（`java.ajax` 返回字符串而不是 Promise）：
/// - 页面侧先查「预取缓存」（`__sr.cache`），命中直接返回；
/// - 未命中就把请求记入 `pending` 并返回空串，由原生补发后**重跑同一段脚本**，
///   第二轮命中缓存，同步语义成立（详见 `WebReplayPlanner`）；
/// - 需要真正异步的脚本用 `await java.ajaxAsync(...)`，走原生消息桥（返回 Promise）。
///
/// 本文件的 JS 会被 `WebContextScript.wrapper(...)` 包进一个 async IIFE，
/// 末尾通过 `globalThis.__srEnvelope` 把结果、待补请求、变量写入、Cookie 写入
/// 一次性交回原生——避免「脚本成功了但副作用丢了一半」。
enum WebContextScript {

    /// 页面侧垫片：建立 `java` / `source` / `cookie` / `cache` 命名空间。
    static let prelude: String = #"""
(function () {
  var S = (globalThis.__sr && typeof globalThis.__sr === 'object') ? globalThis.__sr : {};
  var pageURL = String(S.page || '');
  var cache = (S.cache && typeof S.cache === 'object') ? S.cache : {};
  var vars = (S.vars && typeof S.vars === 'object') ? S.vars : {};
  var pendingList = [];
  var puts = {};
  var removes = [];
  var setCookies = [];
  var logs = [];

  function isObject(v) { return v !== null && typeof v === 'object'; }
  function isArray(v) { return Object.prototype.toString.call(v) === '[object Array]'; }
  function str(v) { return (v === undefined || v === null) ? '' : String(v); }
  function trim(v) { return str(v).replace(/^\s+|\s+$/g, ''); }
  // 缓存键与原生侧 WebBridgeRequest.cacheKey 必须逐字节一致：
  // 动作名 + U+001F + 原始描述（仅去首尾空白）。
  function keyOf(kind, raw) { return kind + '\u001f' + trim(raw); }

  // ---- 同步请求：查缓存 / 记账 ----
  function lookup(kind, raw) {
    var key = keyOf(kind, raw);
    if (Object.prototype.hasOwnProperty.call(cache, key)) { return cache[key]; }
    return null;
  }
  function record(kind, raw) {
    var clean = trim(raw);
    if (!clean) { return null; }
    pendingList.push({ kind: kind, raw: clean });
    return null;
  }
  function request(kind, raw) {
    var hit = lookup(kind, raw);
    if (hit) { return hit; }
    return record(kind, raw);
  }
  function responseOf(entry) {
    entry = (entry && typeof entry === 'object') ? entry : {};
    var body = (entry.body === undefined || entry.body === null) ? '' : String(entry.body);
    var headers = (entry.headers && typeof entry.headers === 'object') ? entry.headers : {};
    var code = (entry.code === undefined || entry.code === null) ? 0 : entry.code;
    return {
      code: code,
      __code: code,
      __body: body,
      __headers: headers,
      body: function () { return body; },
      headers: function () { return headers; },
      header: function (name) { return headers[name] || headers[String(name).toLowerCase()] || null; },
      toString: function () { return body; }
    };
  }

  // ---- 异步请求：原生消息桥（返回值是 Promise）----
  function bridgeHandler() {
    try {
      if (globalThis.webkit && globalThis.webkit.messageHandlers &&
          globalThis.webkit.messageHandlers.swiftreadWebContext) {
        return globalThis.webkit.messageHandlers.swiftreadWebContext;
      }
    } catch (e) {}
    return null;
  }
  function nativeCall(action, raw) {
    var handler = bridgeHandler();
    if (!handler) {
      return Promise.resolve({ code: -1, body: '', headers: {}, error: '网页原生桥不可用' });
    }
    try {
      var reply = handler.postMessage({ action: action, payload: { raw: str(raw) } });
      if (reply && typeof reply.then === 'function') { return reply; }
      return Promise.resolve(reply || { code: -1, body: '', headers: {} });
    } catch (e) {
      return Promise.resolve({ code: -1, body: '', headers: {}, error: str(e && e.message) });
    }
  }

  function specString(method, url, body, headers) {
    var hasBody = body !== undefined && body !== null && str(body) !== '';
    var hasHeaders = isObject(headers) && !isArray(headers) && Object.keys(headers).length > 0;
    if (!hasBody && !hasHeaders) { return str(url); }
    var options = { method: method };
    if (hasBody) { options.body = str(body); }
    if (hasHeaders) { options.headers = headers; }
    return str(url) + ',' + JSON.stringify(options);
  }

  // ---- java 命名空间（保留页面可能已有的实现，只补缺失部分）----
  var java = isObject(globalThis.java) ? globalThis.java : {};

  java.ajax = function (spec) {
    var entry = request('ajax', spec);
    return entry ? str(entry.body) : '';
  };
  // 阅读 3.0 把 ajax 改名为 connect，两套写法都要能用。
  java.connect = java.ajax;
  java.ajaxAsync = function (spec) {
    return nativeCall('ajax', spec).then(function (reply) {
      return (reply && reply.body) ? str(reply.body) : '';
    });
  };
  // 单参 = 读书源变量；双参 = HTTP GET（与 JSContext 里的 java 垫片保持一致）。
  java.get = function (url, headers) {
    if (headers === undefined || headers === null) {
      var key = str(url);
      if (Object.prototype.hasOwnProperty.call(vars, key)) { return str(vars[key]); }
    }
    return responseOf(request('get', specString('GET', url, null, headers)));
  };
  java.post = function (url, body, headers) {
    return responseOf(request('post', specString('POST', url, body, headers)));
  };
  java.getAsync = function (url, headers) {
    return nativeCall('get', specString('GET', url, null, headers)).then(responseOf);
  };
  java.postAsync = function (url, body, headers) {
    return nativeCall('post', specString('POST', url, body, headers)).then(responseOf);
  };

  // ---- 变量（source.getVariable / java.put）----
  java.put = function (key, value) {
    var name = str(key);
    var text = (value === undefined || value === null) ? '' : str(value);
    if (!name) { return value; }
    vars[name] = text;
    puts[name] = text;
    for (var i = removes.length - 1; i >= 0; i--) { if (removes[i] === name) { removes.splice(i, 1); } }
    return value;
  };
  java.remove = function (key) {
    var name = str(key);
    if (!name) { return; }
    delete vars[name];
    delete puts[name];
    if (removes.indexOf(name) < 0) { removes.push(name); }
  };

  // ---- 选择器（阅读的 class.x / tag.div / id.x 写法转 CSS）----
  function legadoStep(step) {
    var text = trim(step);
    if (!text) { return ''; }
    var lower = text.toLowerCase();
    if (lower.indexOf('tag.') === 0) { return text.slice(4); }
    if (lower.indexOf('class.') === 0) { return '.' + text.slice(6); }
    if (lower.indexOf('id.') === 0) { return '#' + text.slice(3); }
    return text;
  }
  function legadoCss(selector) {
    var text = trim(selector);
    if (!text) { return ''; }
    var steps = text.split('@');
    var css = legadoStep(steps[0]);
    for (var i = 1; i < steps.length; i++) {
      var lower = str(steps[i]).toLowerCase();
      if (lower === 'text' || lower === 'textnodes' || lower === 'owntext' ||
          lower === 'html' || lower === 'all') { break; }
      var part = legadoStep(steps[i]);
      if (part) { css += (css ? ' ' : '') + part; }
    }
    return css;
  }
  function ownText(node) {
    if (!node || !node.childNodes) { return ''; }
    var out = '';
    for (var i = 0; i < node.childNodes.length; i++) {
      if (node.childNodes[i].nodeType === 3) { out += str(node.childNodes[i].nodeValue); }
    }
    return out;
  }
  function toRoot(node) {
    if (typeof node === 'string') {
      var holder = document.createElement('div');
      holder.innerHTML = node;
      return holder;
    }
    if (node && typeof node.querySelectorAll === 'function') { return node; }
    return document;
  }
  java.getString = function (selector, node) {
    var sel = trim(selector);
    if (!sel) { return ''; }
    var root = toRoot(node);
    var lower = sel.toLowerCase();
    if (lower === 'text' || lower === '@text' || lower === 'all') { return str(root.textContent); }
    if (lower === 'owntext' || lower === 'textnodes' || lower === '@owntext') { return ownText(root); }
    if (lower === 'html' || lower === '@html') { return str(root.innerHTML); }
    if (sel.charAt(0) === '@') {
      try { return str(root.getAttribute(sel.slice(1))); } catch (e) { return ''; }
    }
    var nodes;
    try { nodes = root.querySelectorAll(legadoCss(sel)); } catch (e) { return ''; }
    var out = '';
    for (var i = 0; i < nodes.length; i++) { out += str(nodes[i].textContent); }
    return out;
  };
  java.getElements = function (selector) {
    var nodes;
    try { nodes = document.querySelectorAll(legadoCss(selector)); } catch (e) { return []; }
    var out = [];
    for (var i = 0; i < nodes.length; i++) { out.push(str(nodes[i].outerHTML)); }
    return out;
  };

  // ---- Cookie / 凭证 ----
  function hostOf(url) {
    var text = trim(url);
    if (!text) { return ''; }
    if (typeof URL === 'function') {
      try { return new URL(text, pageURL || undefined).hostname.toLowerCase(); } catch (e) {}
    }
    var match = text.match(/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/([^\/?#]+)/);
    if (!match) { return ''; }
    return match[1].split('@').pop().split(':')[0].toLowerCase();
  }
  function domainMatches(host, domain) {
    if (!host || !domain) { return false; }
    if (host === domain) { return true; }
    return host.length > domain.length + 1 &&
      host.slice(-(domain.length + 1)) === '.' + domain;
  }
  function documentCookies() {
    var out = [];
    var raw = '';
    try { raw = str(document.cookie); } catch (e) { raw = ''; }
    if (!raw) { return out; }
    var parts = raw.split(';');
    for (var i = 0; i < parts.length; i++) {
      var piece = trim(parts[i]);
      var eq = piece.indexOf('=');
      if (eq <= 0) { continue; }
      out.push({ name: piece.slice(0, eq), value: piece.slice(eq + 1) });
    }
    return out;
  }
  java.getCookie = function (url) {
    var target = trim(url) || pageURL;
    var host = hostOf(target);
    var list = [];
    var stored = isArray(S.cookies) ? S.cookies : [];
    for (var i = 0; i < stored.length; i++) {
      var cookie = stored[i] || {};
      var domain = str(cookie.domain).replace(/^\./, '').toLowerCase();
      if (domainMatches(host, domain)) { list.push(cookie); }
    }
    // 页面自己写的 Cookie 就是当前源的凭证，必须一并算进来。
    if (host && host === hostOf(pageURL)) { list = list.concat(documentCookies()); }
    var seen = {};
    var pairs = [];
    for (var k = 0; k < list.length; k++) {
      var name = str(list[k].name);
      if (!name || seen[name]) { continue; }
      seen[name] = true;
      pairs.push(name + '=' + str(list[k].value));
    }
    return pairs.join('; ');
  };
  java.setCookie = function (url, value) {
    var target = trim(url) || pageURL;
    var text = str(value);
    if (!text) { return; }
    setCookies.push({ url: target, value: text });
    if (hostOf(target) && hostOf(target) === hostOf(pageURL)) {
      try {
        var parts = text.split(';');
        for (var i = 0; i < parts.length; i++) {
          var piece = trim(parts[i]);
          if (piece) { document.cookie = piece + '; path=/'; }
        }
      } catch (e) {}
    }
  };

  // ---- 编码 / 摘要工具 ----
  function utf8Binary(text) { return unescape(encodeURIComponent(str(text))); }
  function binaryUtf8(binary) { return decodeURIComponent(escape(binary)); }
  // base64 自己实现而不是用 btoa/atob：JavaScriptCore 里没有这两个全局函数
  //（离线单测与部分 WebKit 构建都没有），依赖它们会让 java.base64Encode 静默返回空串。
  var B64_TABLE = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  function base64EncodeBinary(binary) {
    var out = '';
    for (var i = 0; i < binary.length; i += 3) {
      var b0 = binary.charCodeAt(i) & 255;
      var b1 = i + 1 < binary.length ? binary.charCodeAt(i + 1) & 255 : NaN;
      var b2 = i + 2 < binary.length ? binary.charCodeAt(i + 2) & 255 : NaN;
      out += B64_TABLE.charAt(b0 >> 2);
      out += isNaN(b1) ? B64_TABLE.charAt((b0 & 3) << 4)
        : B64_TABLE.charAt(((b0 & 3) << 4) | (b1 >> 4));
      out += isNaN(b1) ? '='
        : (isNaN(b2) ? B64_TABLE.charAt((b1 & 15) << 2)
          : B64_TABLE.charAt(((b1 & 15) << 2) | (b2 >> 6)));
      out += isNaN(b2) ? '=' : B64_TABLE.charAt(b2 & 63);
    }
    return out;
  }
  function base64DecodeBinary(text) {
    var clean = str(text).replace(/\s+/g, '').replace(/=+$/, '');
    var out = '';
    var buffer = 0;
    var bits = 0;
    for (var i = 0; i < clean.length; i++) {
      var value = B64_TABLE.indexOf(clean.charAt(i));
      if (value < 0) { continue; }
      buffer = (buffer << 6) | value;
      bits += 6;
      if (bits >= 8) {
        bits -= 8;
        out += String.fromCharCode((buffer >> bits) & 255);
      }
    }
    return out;
  }
  java.base64Encode = function (text) {
    try { return base64EncodeBinary(utf8Binary(text)); } catch (e) { return ''; }
  };
  java.base64Decode = function (text) {
    try { return binaryUtf8(base64DecodeBinary(text)); } catch (e) { return ''; }
  };
  function hexBytes(text) {
    var clean = str(text).replace(/\\s+/g, '');
    var out = [];
    for (var i = 0; i + 1 < clean.length; i += 2) {
      var value = parseInt(clean.slice(i, i + 2), 16);
      if (!isNaN(value)) { out.push(value & 255); }
    }
    return out;
  }
  function hexEncode(value) {
    var bytes = [];
    if (Array.isArray(value)) {
      bytes = value;
    } else {
      var binary = utf8Binary(value);
      for (var i = 0; i < binary.length; i++) { bytes.push(binary.charCodeAt(i) & 255); }
    }
    var out = '';
    for (var j = 0; j < bytes.length; j++) {
      var v = bytes[j] & 255;
      out += (v < 16 ? '0' : '') + v.toString(16);
    }
    return out;
  }
  java.hexDecodeToByteArray = function (text) { return hexBytes(text); };
  java.hexDecodeToString = function (text) {
    try {
      var bytes = hexBytes(text);
      var binary = '';
      for (var i = 0; i < bytes.length; i++) { binary += String.fromCharCode(bytes[i]); }
      return binaryUtf8(binary);
    } catch (e) { return ''; }
  };
  java.hexEncodeToString = function (value) {
    try { return hexEncode(value); } catch (e) { return ''; }
  };
  java.urlEncode = function (text) {
    return encodeURIComponent(str(text)).replace(/%20/g, '+').replace(/[!'()*]/g, function (c) {
      return '%' + c.charCodeAt(0).toString(16).toUpperCase();
    });
  };
  java.decodeURI = function (text) {
    var replaced = str(text).replace(/\+/g, '%20');
    try { return decodeURIComponent(replaced); } catch (e) { return replaced; }
  };
  java.htmlFormat = function (html) {
    var holder = document.createElement('div');
    holder.innerHTML = str(html);
    return str(holder.textContent);
  };
  java.log = function (message) {
    var text = str(message);
    logs.push(text);
    try { if (typeof console !== 'undefined' && console.log) { console.log(text); } } catch (e) {}
  };
  java.timeFormat = function (timestamp) {
    var date = new Date(Number(timestamp) || 0);
    if (isNaN(date.getTime())) { return ''; }
    return date.getFullYear() + '/' + (date.getMonth() + 1) + '/' + date.getDate();
  };

  // MD5：浏览器不提供同步摘要（crypto.subtle 只有 Promise），
  // 而书源的签名规则必须同步拿到结果，这里内置实现。
  var MD5_S = [7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21];
  var MD5_K = [];
  (function () {
    for (var i = 0; i < 64; i++) {
      MD5_K[i] = Math.floor(Math.abs(Math.sin(i + 1)) * 4294967296);
    }
  })();
  function md5Hex(input) {
    var bytes = [];
    var text = utf8Binary(input);
    for (var i = 0; i < text.length; i++) { bytes.push(text.charCodeAt(i) & 255); }
    var bitLength = bytes.length * 8;
    bytes.push(0x80);
    while (bytes.length % 64 !== 56) { bytes.push(0); }
    for (var b = 0; b < 4; b++) { bytes.push(Math.floor(bitLength / Math.pow(2, 8 * b)) & 255); }
    for (var h = 0; h < 4; h++) { bytes.push(Math.floor(bitLength / Math.pow(2, 32 + 8 * h)) & 255); }

    var a0 = 0x67452301, b0 = 0xefcdab89 | 0, c0 = 0x98badcfe | 0, d0 = 0x10325476;
    for (var offset = 0; offset < bytes.length; offset += 64) {
      var M = [];
      for (var w = 0; w < 16; w++) {
        M[w] = bytes[offset + w * 4] |
          (bytes[offset + w * 4 + 1] << 8) |
          (bytes[offset + w * 4 + 2] << 16) |
          (bytes[offset + w * 4 + 3] << 24);
      }
      var A = a0, B = b0, C = c0, D = d0;
      for (var step = 0; step < 64; step++) {
        var F, g;
        if (step < 16) { F = (B & C) | (~B & D); g = step; }
        else if (step < 32) { F = (D & B) | (~D & C); g = (5 * step + 1) % 16; }
        else if (step < 48) { F = B ^ C ^ D; g = (3 * step + 5) % 16; }
        else { F = C ^ (B | ~D); g = (7 * step) % 16; }
        F = (F + A + MD5_K[step] + M[g]) | 0;
        A = D; D = C; C = B;
        var shift = MD5_S[(step >> 4) * 4 + (step % 4)];
        B = (B + ((F << shift) | (F >>> (32 - shift)))) | 0;
      }
      a0 = (a0 + A) | 0; b0 = (b0 + B) | 0; c0 = (c0 + C) | 0; d0 = (d0 + D) | 0;
    }
    function wordHex(value) {
      var out = '';
      for (var i = 0; i < 4; i++) {
        var byte = (value >>> (8 * i)) & 255;
        out += (byte < 16 ? '0' : '') + byte.toString(16);
      }
      return out;
    }
    return wordHex(a0) + wordHex(b0) + wordHex(c0) + wordHex(d0);
  }
  java.md5Encode = function (text) { return md5Hex(text); };
  java.md5 = java.md5Encode;

  // ---- cookie / cache 命名空间（阅读 3.0 的写法）----
  var cookie = isObject(globalThis.cookie) ? globalThis.cookie : {};
  cookie.get = function (url) { return java.getCookie(url); };
  cookie.getCookie = java.getCookie;
  cookie.setCookie = java.setCookie;
  cookie.getKey = function (url, key) {
    var header = java.getCookie(url);
    var parts = header ? header.split(';') : [];
    for (var i = 0; i < parts.length; i++) {
      var piece = trim(parts[i]);
      var eq = piece.indexOf('=');
      if (eq > 0 && piece.slice(0, eq) === str(key)) { return piece.slice(eq + 1); }
    }
    return '';
  };
  cookie.removeCookie = function () { return false; };

  var cacheApi = isObject(globalThis.cache) ? globalThis.cache : {};
  cacheApi.get = function (key) {
    var value = vars['__cache__' + str(key)];
    return (value === undefined) ? '' : str(value);
  };
  cacheApi.put = function (key, value) {
    java.put('__cache__' + str(key), value);
    return value;
  };

  // ---- source 对象（jsLib 常用 source.key / getVariable）----
  var sourceObj = isObject(globalThis.source) ? globalThis.source : {};
  var sourceInfo = isObject(S.source) ? S.source : {};
  sourceObj.key = str(sourceInfo.key);
  sourceObj.bookSourceUrl = str(sourceInfo.key);
  sourceObj.bookSourceName = str(sourceInfo.name);
  if (sourceObj.name === undefined) { sourceObj.name = str(sourceInfo.name); }
  sourceObj.getKey = function () { return str(sourceInfo.key); };
  sourceObj.getName = function () { return str(sourceInfo.name); };
  var sourceVariableKey = '__swiftread_legado_source_variable__';
  sourceObj.getVariable = function (key) {
    if (arguments.length === 0 || key === undefined || key === null) {
      return Object.prototype.hasOwnProperty.call(vars, sourceVariableKey)
        ? str(vars[sourceVariableKey]) : '';
    }
    return java.get(str(key));
  };
  sourceObj.putVariable = function (key, value) {
    if (arguments.length < 2) { return sourceObj.setVariable(key); }
    return sourceObj.setVariable(key, value);
  };
  sourceObj.setVariable = function () {
    if (arguments.length === 0) {
      java.put(sourceVariableKey, '');
      return '';
    }
    if (arguments.length === 1) {
      var whole = (arguments[0] === undefined || arguments[0] === null)
        ? '' : str(arguments[0]);
      java.put(sourceVariableKey, whole);
      return arguments[0];
    }
    return java.put(arguments[0], arguments[1]);
  };
  sourceObj.removeVariable = function (key) {
    if (arguments.length === 0 || key === undefined || key === null) {
      java.remove(sourceVariableKey);
    } else {
      java.remove(str(key));
    }
  };
  sourceObj.get = function (key, defaultValue) {
    var value = java.get(key);
    return (value === '' && defaultValue !== undefined) ? defaultValue : value;
  };
  sourceObj.put = sourceObj.putVariable;

  // ---- 页面身份 ----
  try { if (globalThis.baseUrl === undefined) { globalThis.baseUrl = pageURL; } } catch (e) {}
  try {
    if (globalThis.src === undefined) {
      globalThis.src = str(document.documentElement && document.documentElement.outerHTML);
    }
  } catch (e) {}

  // ---- 结果信封 ----
  globalThis.__srEnvelope = function (value, error) {
    var kind = 'empty';
    var serialized = null;
    if (value === undefined || value === null) {
      kind = 'empty';
    } else if (typeof value === 'string') {
      kind = 'string';
      serialized = value;
    } else if (typeof value === 'number' || typeof value === 'boolean') {
      kind = 'scalar';
      serialized = String(value);
    } else if (value && value.nodeType === 1) {
      kind = 'html';
      serialized = str(value.outerHTML);
    } else if (isArray(value)) {
      kind = 'array';
      var list = [];
      for (var i = 0; i < value.length; i++) {
        var item = value[i];
        if (item === undefined || item === null) { list.push(''); }
        else if (typeof item === 'string') { list.push(item); }
        else if (item && item.nodeType === 1) { list.push(str(item.outerHTML)); }
        else if (typeof item === 'number' || typeof item === 'boolean') { list.push(String(item)); }
        else {
          try { list.push(JSON.stringify(item)); } catch (e) { list.push(String(item)); }
        }
      }
      serialized = list;
    } else {
      kind = 'json';
      try { serialized = JSON.stringify(value); } catch (e) { kind = 'string'; serialized = String(value); }
    }
    var envelope = {
      kind: kind,
      value: serialized,
      pending: pendingList,
      puts: puts,
      removes: removes,
      setCookies: setCookies,
      logs: logs,
      error: error,
      round: (S.round || 1)
    };
    globalThis.__srLastEnvelope = envelope;
    // 离线单测用：JSContext 里挂一个同步 sink，避免依赖 Promise 微任务队列。
    if (typeof globalThis.__srSink === 'function') {
      try { globalThis.__srSink(JSON.stringify(envelope)); } catch (e) {}
    }
    return envelope;
  };

  globalThis.java = java;
  globalThis.cookie = cookie;
  globalThis.cache = cacheApi;
  globalThis.source = sourceObj;
})();
"""#

    /// 构造每轮的注入脚本：页面地址、轮次、书源变量、Cookie、请求缓存。
    ///
    /// 全部经 JSON 序列化注入，避免把 Cookie / 变量值直接拼进 JS 源码
    /// （引号、反斜杠、换行都会破坏脚本，且是注入面）。
    static func bootstrap(pageURL: String,
                          round: Int,
                          sourceKey: String = "",
                          sourceName: String = "",
                          variables: [String: String] = [:],
                          cookies: [WebCookie] = [],
                          cache: [String: WebBridgeResponse] = [:],
                          headers: [String: String] = [:]) -> String {
        let payload: [String: Any] = [
            "page": pageURL,
            "round": round,
            "source": ["key": sourceKey, "name": sourceName],
            "vars": variables,
            "headers": headers,
            "cookies": cookies.map { cookie -> [String: Any] in
                var item: [String: Any] = [
                    "name": cookie.name,
                    "value": cookie.value,
                    "domain": cookie.domain,
                    "path": cookie.path,
                    "secure": cookie.secure
                ]
                if let expires = cookie.expires {
                    item["expires"] = expires.timeIntervalSince1970
                }
                return item
            },
            "cache": cache.reduce(into: [String: Any]()) { result, pair in
                result[pair.key] = pair.value.cacheEntry
            }
        ]
        let json: String
        if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                  options: [.sortedKeys, .withoutEscapingSlashes]),
           let text = String(data: data, encoding: .utf8) {
            json = text
        } else {
            json = "{\"page\":\"\",\"round\":1}"
        }
        // `result` 必须逐轮清空：页面上下文是复用的，上一轮脚本写的全局 `result`
        // 会让这一轮「没写 result」也命中旧值，表现为章节内容错乱。
        return """
        globalThis.__sr = \(json);
        try { delete globalThis.result; } catch (e) { globalThis.result = undefined; }
        """
    }

    /// 组装一次执行脚本：注入 → 垫片 → 用户脚本 → 信封。
    ///
    /// 返回 Promise（async IIFE）：`await java.ajaxAsync(...)` 的脚本能被原生
    /// `callAsyncJavaScript` 正确等待；纯同步脚本同样按同步方式跑完，
    /// 不会因为包了一层 async 而改变语义。
    static func wrapper(prelude: String = prelude, bootstrap: String, userCode: String) -> String {
        """
        (async function () {
        \(bootstrap)
        \(prelude)
          var __srValue;
          var __srError = null;
          try {
            __srValue = await (async function () {
        \(userCode)
            })();
          } catch (e) {
            __srError = String((e && e.message) ? e.message : e);
          }
          if (__srError === null) {
            var __srGlobalResult;
            try { __srGlobalResult = globalThis.result; } catch (e) { __srGlobalResult = undefined; }
            if (__srGlobalResult !== undefined && __srGlobalResult !== null && __srGlobalResult !== '') {
              __srValue = __srGlobalResult;
            }
          }
          return globalThis.__srEnvelope(__srValue, __srError);
        })()
        """
    }
}
