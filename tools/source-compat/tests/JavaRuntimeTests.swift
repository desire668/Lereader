import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation
import CoreGraphics
import ImageIO

extension UnitTests {
    @MainActor
    static func runJavaRuntimeTests() async {
        print("\nJava 运行时垫片")
        func js(_ code: String) -> String {
            let context = LegadoRuleContext(source: BookSource.placeholder,
                                            baseURL: URL(string: "https://jr.example/"))
            return LegadoJavaScriptEngine.shared.evaluate(code, result: "", context: context).first ?? ""
        }
        func jsBytes(_ code: String) -> [Int] {
            let raw = js("JSON.stringify(\(code))")
            guard let data = raw.data(using: .utf8),
                  let array = (try? JSONSerialization.jsonObject(with: data)) as? [Int] else { return [] }
            return array
        }
        func md5hex(_ text: String) -> String {
            let digest = Insecure.MD5.hash(data: Data(text.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        func hex(_ bytes: [Int]) -> String {
            bytes.map { String(format: "%02x", $0 & 0xFF) }.joined()
        }
        // MessageDigest：MD5 已知向量 + update 累积 + 无 Packages 前缀写法。
        check("MD5 向量",
              hex(jsBytes("Packages.java.security.MessageDigest.getInstance('MD5').digest(new Packages.java.lang.String('abc').getBytes('UTF-8'))")),
              md5hex("abc"))
        check("MD5 无 Packages 前缀",
              hex(jsBytes("java.security.MessageDigest.getInstance('MD5').digest(new java.lang.String('abc').getBytes('UTF-8'))")),
              md5hex("abc"))
        check("SHA-256 update 累积",
              js("var md=Packages.java.security.MessageDigest.getInstance('SHA-256');md.update(new Packages.java.lang.String('ab').getBytes('UTF-8'));md.update([99]);md.digest().map(function(x){return ('0'+(x&255).toString(16)).slice(-2);}).join('')"),
              hex(SHA256.hash(data: Data("abc".utf8)).map { Int($0) }))
        // java.lang.String：字节数组 ↔ 字符串往返（含 ISO-8859-1）。
        check("String 往返 UTF-8",
              js("String(new Packages.java.lang.String(new Packages.java.lang.String('斗破苍穹').getBytes('UTF-8'), 'UTF-8'))"),
              "斗破苍穹")
        check("String Latin1 往返",
              js("var b=new Packages.java.lang.String('ab\\u00ff').getBytes('ISO-8859-1');''+b.length+','+b[2]"),
              "3,255")
        check("String Latin1 解码",
              js("String(new Packages.java.lang.String([104,105,255], 'ISO-8859-1')).charCodeAt(2)"),
              "255")
        // java.util.Base64：RFC 4648 向量。
        check("Base64 编码", js("Packages.java.util.Base64.getEncoder().encodeToString(new Packages.java.lang.String('foobar').getBytes('UTF-8'))"), "Zm9vYmFy")
        check("Base64 解码", js("String(new Packages.java.lang.String(Packages.java.util.Base64.getDecoder().decode('Zm9vYmFy'), 'UTF-8'))"), "foobar")
        check("Base64 中文往返", js("String(new Packages.java.lang.String(Packages.java.util.Base64.getDecoder().decode(Packages.java.util.Base64.getEncoder().encodeToString(new Packages.java.lang.String('萧炎').getBytes('UTF-8'))), 'UTF-8'))"), "萧炎")
        // b64encode 余数组回归：曾把 1/2 字节余数组的第 2/3 字符误编码为 '=' 丢数据。
        // RFC 4648 全向量（android.util.Base64.encodeToString 内部即 JS b64encode）。
        check("b64encode 1 字节余数组",
              js("Packages.android.util.Base64.encodeToString(new Packages.java.lang.String('fooba').getBytes('UTF-8'), 0)"),
              "Zm9vYmE=")
        check("b64encode 2 字节余数组",
              js("Packages.android.util.Base64.encodeToString(new Packages.java.lang.String('foob').getBytes('UTF-8'), 0)"),
              "Zm9vYg==")
        check("b64encode 整组",
              js("Packages.android.util.Base64.encodeToString(new Packages.java.lang.String('foobar').getBytes('UTF-8'), 0)"),
              "Zm9vYmFy")
        // javax.crypto AES：FIPS-197 ECB 向量 + CBC 往返。
        // FIPS-197 C.1：key 000102…0f，明文 001122…ff → 69c4e0d86a7b0430d8cdb78070b4c55a（PKCS7 补整块）。
        check("AES-ECB FIPS-197 向量",
              js("var c=Packages.javax.crypto.Cipher.getInstance('AES/ECB/PKCS5Padding');c.init(Packages.javax.crypto.Cipher.ENCRYPT_MODE,new Packages.javax.crypto.spec.SecretKeySpec([0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15],'AES'));c.doFinal([0x00,0x11,0x22,0x33,0x44,0x55,0x66,0x77,0x88,0x99,0xaa,0xbb,0xcc,0xdd,0xee,0xff]).slice(0,16).map(function(x){return ('0'+(x&255).toString(16)).slice(-2);}).join('')"),
              "69c4e0d86a7b0430d8cdb78070b4c55a")
        check("AES-CBC 往返",
              js("var k=[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16];var iv=[9,9,9,9,9,9,9,9,9,9,9,9,9,9,9,9];var e=Packages.javax.crypto.Cipher.getInstance('AES/CBC/PKCS5Padding');e.init(Packages.javax.crypto.Cipher.ENCRYPT_MODE,new Packages.javax.crypto.spec.SecretKeySpec(k,'AES'),new Packages.javax.crypto.spec.IvParameterSpec(iv));var d=Packages.javax.crypto.Cipher.getInstance('AES/CBC/PKCS5Padding');d.init(Packages.javax.crypto.Cipher.DECRYPT_MODE,new Packages.javax.crypto.spec.SecretKeySpec(k,'AES'),new Packages.javax.crypto.spec.IvParameterSpec(iv));var pt='斗破苍穹测试';var out=String(new Packages.java.lang.String(d.doFinal(e.doFinal(new Packages.java.lang.String(pt).getBytes('UTF-8'))),'UTF-8'));out===pt+''"),
              "true")
        // java.lang.StringBuilder（URLConnection 读流时逐行 append）与 Uint8Array 形态的字节输入。
        check("java.lang.StringBuilder 拼接",
              js("var sb=new Packages.java.lang.StringBuilder();sb.append('a').append('b').append(1);''+sb.length()+','+sb.toString()"),
              "3,ab1")
        check("AES-CBC 解密 Uint8Array 输入",
              js("var k=new Packages.java.lang.String('my2ecret782ecret').getBytes('UTF-8');var e=Packages.javax.crypto.Cipher.getInstance('AES/CBC/PKCS5Padding');e.init(Packages.javax.crypto.Cipher.ENCRYPT_MODE,new Packages.javax.crypto.spec.SecretKeySpec(k,'AES'),new Packages.javax.crypto.spec.IvParameterSpec(k));var ct=e.doFinal(new Packages.java.lang.String('hello').getBytes('UTF-8'));var d=Packages.javax.crypto.Cipher.getInstance('AES/CBC/PKCS5Padding');d.init(Packages.javax.crypto.Cipher.DECRYPT_MODE,new Packages.javax.crypto.spec.SecretKeySpec(k,'AES'),new Packages.javax.crypto.spec.IvParameterSpec(k));String(new Packages.java.lang.String(d.doFinal(new Uint8Array(ct)),'UTF-8'))"),
              "hello")
        check("java.connect 存在", js("typeof java.connect==='function'"), "true")
        // BigInteger：进制 / modPow / signum+bytes / 随机构造。
        check("BigInteger 十六进制", js("new Packages.java.math.BigInteger('1a',16).toString(10)"), "26")
        check("BigInteger modPow", js("Packages.java.math.BigInteger.valueOf(2).modPow(new Packages.java.math.BigInteger('10',16), new Packages.java.math.BigInteger('f',16)).toString(10)"), "1")
        check("BigInteger signum+bytes", js("new Packages.java.math.BigInteger(1,[255,254]).toString(16)"), "fffe")
        check("BigInteger 中文进制", js("var P=new Packages.java.math.BigInteger('fffffffffffffffffffffffffffffffeffffffff',16);P.subtract(Packages.java.math.BigInteger.ONE).compareTo(Packages.java.math.BigInteger.ZERO)"), "1")
        check("BigInteger 随机构造",
              js("var pk=new Packages.java.math.BigInteger(256,new Packages.java.security.SecureRandom());pk.toString(16).length>0&&pk.compareTo(Packages.java.math.BigInteger.ZERO)>=0"),
              "true")
        // java.util.UUID / Arrays / SecureRandom。
        check("UUID 格式",
              js("var u=Packages.java.util.UUID.randomUUID();/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(u)"),
              "true")
        check("Arrays.copyOfRange", js("JSON.stringify(Packages.java.util.Arrays.copyOfRange([1,2,3,4,5],1,3))"), "[2,3]")
        check("ArrayList add/size/get",
              js("var out=new Packages.java.util.ArrayList();out.add('a');out.add('b');''+out.size()+','+out.get(1)"),
              "2,b")
        check("ArrayList iterator",
              js("var out=new Packages.java.util.ArrayList();out.add('a');out.add('b');var it=out.iterator();var text='';while(it.hasNext())text+=it.next();text"),
              "ab")
        // Rhino 书源常写 `Packages.org.jsoup.Jsoup.parse(...)`（绅士漫画等）。
        check("Packages.org.jsoup.Jsoup.parse",
              js("var d=Packages.org.jsoup.Jsoup.parse('<div id=\"topImgCon\"><div class=\"itemBox\"><div class=\"itemImg\"><a href=\"/photos-index-aid-9.html\">x</a></div></div></div>');''+d.select('#topImgCon .itemBox').size()+','+d.select('#topImgCon .itemBox').get(0).select('.itemImg a[href]').first().attr('href')"),
              "1,/photos-index-aid-9.html")
        check("Arrays.asList 支持列表方法",
              js("var out=Packages.java.util.Arrays.asList('a','b');out.add('c');''+out.size()+','+out.get(2)"),
              "3,c")
        check("HashMap put/get/keySet",
              js("var map=new Packages.java.util.HashMap();map.put('a',1);map.put('b',2);var keys=map.keySet();''+map.size()+','+map.get('b')+','+keys.contains('a')"),
              "2,2,true")
        check("HashMap JSON 序列化",
              js("var map=new Packages.java.util.HashMap();map.put('a',1);JSON.stringify(map)"),
              #"{"a":1}"#)
        // 禁漫等 jsLib 返回 ArrayList<LinkedHashMap>：Rhino 的 Map.toString() 是
        // `{k=v}` 不是 JSON，JS 引擎输出必须按 JSON 序列化。
        check("LinkedHashMap 输出 JSON",
              js("var m=new Packages.java.util.LinkedHashMap();m.put('k','v');m"),
              #"{"k":"v"}"#)
        check("ArrayList<LinkedHashMap> 输出 JSON",
              js("var out=new Packages.java.util.ArrayList();var m=new Packages.java.util.LinkedHashMap();m.put('name','书目');m.put('bookUrl','https://jr.example/album?id=1');out.add(m);out"),
              #"{"name":"书目","bookUrl":"https://jr.example/album?id=1"}"#)
        // Android 图形垫片 + ruleContent.imageDecode：BitmapFactory / Bitmap / Canvas / Rect。
        func makeTestPNG() -> Data {
            let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
                                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            // CGBitmapContext 默认左下原点：y 0..4 是图片下半部（蓝），y 4..8 是上半部（红）。
            context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 4))
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 4, width: 8, height: 4))
            let image = context.makeImage()!
            let data = NSMutableData()
            let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
            return data as Data
        }
        func pixel(_ data: Data, x: Int, y: Int) -> String {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let cropped = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
                return ""
            }
            var pixel = [UInt8](repeating: 0, count: 4)
            let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8,
                                    bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return pixel.prefix(3).map { String($0) }.joined(separator: ",")
        }
        let sourcePNG = makeTestPNG()
        let originalTop = pixel(sourcePNG, x: 0, y: 0)
        let originalBottom = pixel(sourcePNG, x: 0, y: 7)
        check("imageDecode 原图上下颜色不同", "\(originalTop != originalBottom)", "true")
        let swapRule = """
        (function () {
            var G = Packages.android.graphics;
            var bmp = G.BitmapFactory.decodeByteArray(result, 0, result.length);
            if (!bmp) return result;
            var w = bmp.getWidth(), h = bmp.getHeight();
            var dst = G.Bitmap.createBitmap(w, h, G.Bitmap.Config.ARGB_8888);
            var canvas = new G.Canvas(dst);
            var half = Math.floor(h / 2);
            canvas.drawBitmap(bmp, new G.Rect(0, h - half, w, h), new G.Rect(0, 0, w, half), null);
            canvas.drawBitmap(bmp, new G.Rect(0, 0, w, h - half), new G.Rect(0, half, w, h), null);
            var out = new Packages.java.io.ByteArrayOutputStream();
            dst.compress(G.Bitmap.CompressFormat.PNG, 100, out);
            return out.toByteArray();
        })()
        """
        let decodeContext = LegadoRuleContext(source: BookSource.placeholder,
                                              baseURL: URL(string: "https://jr.example/a.png"))
        let decodedPNG = LegadoJavaScriptEngine.shared.evaluateImageDecode(
            swapRule, data: sourcePNG, src: "https://jr.example/a.png", context: decodeContext)
        check("imageDecode 产出非空字节", "\((decodedPNG?.count ?? 0) > 0)", "true")
        check("imageDecode 条带搬移生效",
              pixel(decodedPNG ?? Data(), x: 0, y: 0), originalBottom)
        check("空壳接口响应识别",
              "\(LegadoJavaScriptEngine.isSoftEmptyAPIEnvelope("{\"code\":200,\"data\":[]}"))", "true")
        check("非空 data 不算空壳",
              "\(LegadoJavaScriptEngine.isSoftEmptyAPIEnvelope("{\"code\":200,\"data\":[1]}"))", "false")
        check("非 200 不算空壳",
              "\(LegadoJavaScriptEngine.isSoftEmptyAPIEnvelope("{\"code\":401,\"data\":[]}"))", "false")
        let mirrorJS = JSContext()!
        mirrorJS.evaluateScript("function hostList(){ return ['a.example','b.example']; }")
        check("线路 host 识别",
              "\(LegadoJavaScriptEngine.isMirrorHost("https://a.example/api", js: mirrorJS))", "true")
        check("非线路 host 排除",
              "\(LegadoJavaScriptEngine.isMirrorHost("https://c.example/api", js: mirrorJS))", "false")
        // coverDecodeJs：result 是 InputStream（read(buf) 填充 buffer）。
        let streamRule = """
        (function () {
            var out = new Packages.java.io.ByteArrayOutputStream();
            var buf = new Packages.java.lang.String('0000000000000000').getBytes();
            var n = result.read(buf);
            while (n > 0) { out.write(buf, 0, n); n = result.read(buf); }
            return out.toByteArray();
        })()
        """
        let coverInput = Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
        let coverContext = LegadoRuleContext(source: BookSource.placeholder,
                                             baseURL: URL(string: "https://jr.example/c.jpg"))
        let coverOut = LegadoJavaScriptEngine.shared.evaluateCoverDecode(
            streamRule, data: coverInput, src: "https://jr.example/c.jpg", context: coverContext)
        check("coverDecodeJs 流式读取",
              coverOut.map { $0.map(String.init).joined(separator: ",") } ?? "", "1,2,3,4,5,6,7,8,9,10")
        // imageDecode 的 AES-CBC 解密（漫蛙：key=iv，Cipher.doFinal(result)）。
        let aesKey = Array("my2ecret782ecret".utf8)
        let aesPlain = Array("PNGDATA".utf8)
        let aesCipher = LegadoJavaRuntime.aes(data: aesPlain, key: aesKey, iv: aesKey,
                                              encrypt: true, ecb: false) ?? []
        let aesRule = """
        (function () {
            var C = Packages.javax.crypto.Cipher;
            var S = Packages.javax.crypto.spec.SecretKeySpec;
            var IV = Packages.javax.crypto.spec.IvParameterSpec;
            var kb = new Packages.java.lang.String('my2ecret782ecret').getBytes('UTF-8');
            var c = C.getInstance('AES/CBC/PKCS5Padding');
            c.init(C.DECRYPT_MODE, new S(kb, 'AES'), new IV(kb));
            return c.doFinal(result);
        })()
        """
        let aesOut = LegadoJavaScriptEngine.shared.evaluateImageDecode(
            aesRule, data: Data(aesCipher), src: "https://jr.example/i.jpg", context: decodeContext)
        check("imageDecode AES-CBC 解密",
              String(data: aesOut ?? Data(), encoding: .utf8) ?? "", "PNGDATA")
        check("URLConnection 支持 setInstanceFollowRedirects",
              js("var c=new Packages.java.net.URL('https://jr.example/x').openConnection();c.setInstanceFollowRedirects(true);typeof c.setInstanceFollowRedirects"),
              "function")
        check("SecureRandom.generateSeed", js("new Packages.java.security.SecureRandom().generateSeed(16).length===16"), "true")
        // java.net.URL + 流垫片（不联网，验证接口形态与错误兜底）。
        check("URL Connection 接口",
              js("var c=new Packages.java.net.URL('https://jr.example/x').openConnection();c.setRequestMethod('POST');c.setDoOutput(true);var o=c.getOutputStream();o.write([104,105],0,2);o.close();''+c.getResponseCode()"),
              "-1")
        // cookie / cache API 存在且可调用。
        check("cookie API 存在",
              js("typeof cookie.removeCookie==='function'&&typeof cookie.getKey==='function'&&typeof cookie.get==='function'"),
              "true")
        check("cache put/get 往返",
              js("cache.put('jr_key','值123');cache.get('jr_key')"),
              "值123")
        check("cache 带过期可读",
              js("cache.put('jr_exp','新值',1);cache.get('jr_exp')"),
              "新值")
        // java.encodeURI（URLEncoder 语义：空格 → +）。
        check("java.encodeURI", js("java.encodeURI('斗破 苍穹(a)')"), "%E6%96%97%E7%A0%B4+%E8%8B%8D%E7%A9%B9%28a%29")
        check("java.decodeURI", js("java.decodeURI('%E6%96%97%E7%A0%B4+%E8%8B%8D%E7%A9%B9')"), "斗破 苍穹")
        // source 对象补齐字段（乐读把搜索代码放备注、笔趣全家桶用 source.key）。
        check("source.key/bookSourceComment",
              js("source.key!==undefined&&typeof source.bookSourceComment==='string'"),
              "true")
        // java.createSymmetricCrypto（点众阅读：AES/CBC/Pkcs7Padding）。
        // 底层 FIPS-197 C.1 向量（字节语义，直接传字节数组）：key=000102…0f，
        // 明文=001122…ff → 69c4e0d8 6a7b0430 d8cdb780 70b4c55a（ECB/NoPadding）。
        check("__aes FIPS-197 ECB 向量",
              js("""
                 var out=java.__aes('AES/ECB/NoPadding',true,[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15],null,[0,17,34,51,68,85,102,119,136,153,170,187,204,221,238,255]);
                 var h='';for(var i=0;i<out.length;i++){var v=out[i]&255;h+=(v<16?'0':'')+v.toString(16);}h
                 """),
              "69c4e0d86a7b0430d8cdb78070b4c55a")
        // RFC 4648 「foob」回归曾暴露 b64encode 对 2 字节余数组误编码为 '=' 丢数据；
        // 该向量（openssl 对照）密文 32 字节 → 恰好覆盖 2 字节余数组。
        check("createSymmetricCrypto CBC encryptBase64 向量",
              js("""
                 var c=java.createSymmetricCrypto('AES/CBC/Pkcs7Padding','0123456789abcdef','abcdef9876543210');
                 c.encryptBase64('点众加密测试')
                 """),
              "HHUq1HSI11lTiKB7pKYqtipxcGczx95KmZ5jqydp6jw=")
        check("createSymmetricCrypto CBC 往返",
              js("""
                 var c=java.createSymmetricCrypto('AES/CBC/Pkcs7Padding','0123456789abcdef','abcdef9876543210');
                 var ct=c.encryptBase64('点众加密测试');
                 c.decryptStr(ct)
                 """),
              "点众加密测试")
        check("createSymmetricCrypto decryptStr Base64 密文",
              js("""
                 var c=java.createSymmetricCrypto('AES/CBC/Pkcs7Padding','0123456789abcdef','abcdef9876543210');
                 var ct=c.encryptBase64('hello dianzhong');
                 c.decryptStr(ct)
                 """),
              "hello dianzhong")
        check("createSymmetricCrypto encryptHex/decryptStr 往返",
              js("""
                 var c=java.createSymmetricCrypto('AES/ECB/Pkcs7Padding','key1234567890abc');
                 var h=c.encryptHex('x');
                 var bs=[];for(var i=0;i<h.length;i+=2)bs.push(parseInt(h.substr(i,2),16));
                 c.decryptStr(String.fromCharCode.apply(null,bs))
                 """),
              "x")
        // 阅读 3.0 的 java.* 字节工具：漫画正文解密规则常用。
        check("java.strToBytes ISO-8859-1",
              js("JSON.stringify(java.strToBytes('é', 'ISO-8859-1'))"),
              "[233]")
        check("java.bytesToStr ISO-8859-1",
              js("java.bytesToStr([233], 'ISO-8859-1')"),
              "é")
        check("java.base64DecodeToByteArray 往返",
              js("JSON.stringify(java.strToBytes(java.bytesToStr(java.base64DecodeToByteArray('5Lit5paH', 0), 'UTF-8')))"),
              "[228,184,173,230,150,135]")
        check("java.base64DecodeToByteArray URL safe",
              js("JSON.stringify(java.base64DecodeToByteArray('-_8', 8))"),
              "[251,255]")
        check("java.base64EncodeToString NO_PADDING",
              js("java.base64EncodeToString([228,184,173], 1)"),
              "5Lit")
        // 真实漫画解密链路（IV 拼在密文前、ISO-8859-1 往返、AES-256-CBC）：
        // 密文由 openssl 生成，明文为两张图片地址的 JSON 数组。
        check("createSymmetricCrypto 接受字节数组密钥与 IV",
              js("""
                 var raw = java.base64DecodeToByteArray('MDEyMzQ1Njc4OWFiY2RlZrNbVkpeaxTAv4GemIa/KwgkAa5nOXbqzYySBuSkUpsH9ptAc+RJzjUrrf0OZCbTat5PVjf4KpBzUGAZ9BynDxs=', 0);
                 var rawStr = java.bytesToStr(raw, 'ISO-8859-1');
                 var ivBytes = java.strToBytes(rawStr.substring(0, 16), 'ISO-8859-1');
                 var ctBytes = java.strToBytes(rawStr.substring(16), 'ISO-8859-1');
                 var key = java.strToBytes('tH1rU6qZ4vU1sK7pN1wO7mX4bY6dQ9gX');
                 var cipher = java.createSymmetricCrypto('aes/cbc/pkcs7padding', key, ivBytes);
                 java.bytesToStr(cipher.decrypt(ctBytes), 'UTF-8');
                 """),
              #"["https://img.example/a.jpg","https://img.example/b.jpg"]"#)
        // 回归：charCodeAt 返回 double，push 构造的数组曾使 JSC 自动 [Int] 桥接
        // Fatal crash（Unable to bridge NSNumber to Int）。改为 Any 手工转换后必须正常。
        check("charCodeAt double 数组桥接不崩",
              js("""
                 var kb=[];var ks='key1234567890abc';
                 for(var i=0;i<16;i++)kb.push(ks.charCodeAt(i));
                 var out=java.__aes('AES/ECB/Pkcs7Padding',true,kb,null,[120]);
                 out.length
                 """),
              "16")
        // java.getElements（Legado 通用 API）：返回元素 outerHTML 数组。
        check("java.getElements 返回 HTML 片段",
              js("""
                 var src='<div class="w"><ul><li>a</li><li>b</li></ul></div>';
                 java.getElements('ul li').join('')
                 """),
              "<li>a</li><li>b</li>")
        check("java.getElements 空页面返回空数组",
              js("var src='';java.getElements('li').length"),
              "0")
        // `@put:{}` / `@get:{}` 变量语法解析（优质粉鲍等短剧集书源）。
        check("splitPutRule 剥离后缀",
              BookSourceService.splitPutRule("h3.-1@text@put:{t:@@h3.-1@text}")?.main ?? "",
              "h3.-1@text")
        check("splitPutRule 规则型 value",
              BookSourceService.splitPutRule("h3@text@put:{t:@@h3.-1@text}")?.put.rule ?? "",
              "@h3.-1@text")
        check("splitPutRule 字面量 value",
              BookSourceService.splitPutRule("a@href@put:{host:example.com}")?.put.literal ?? "",
              "example.com")
        let m23QuotedPut = BookSourceService.splitPutRule(#"title@put:{"bid":"$.id"}"#)
        check("splitPutRule JSON 引号键", m23QuotedPut?.put.key ?? "", "bid")
        check("splitPutRule JSONPath value", m23QuotedPut?.put.rule ?? "", "$.id")
        check("splitPutRule 无后缀返回 nil",
              String(describing: BookSourceService.splitPutRule("h3@text") == nil),
              "true")
        check("getRuleKey 提取变量名",
              BookSourceService.getRuleKey("@get:{t}") ?? "",
              "t")
        // `result.` 前缀 JSON 路径归一化（追光阅读）。
        check("normalizedJSONPath result 前缀",
              BookSourceService.normalizedJSONPath("result.detailedBookInfo.bookChapterAllInfo"),
              "$.result.detailedBookInfo.bookChapterAllInfo")
        check("normalizedJSONPath 裸 result",
              BookSourceService.normalizedJSONPath("result"),
              "$.result")
        check("normalizedJSONPath 普通规则原样",
              BookSourceService.normalizedJSONPath("$.data.list"),
              "$.data.list")

        // `<js>...</js>尾随选择器`（全本小说等 14 条书源的列表写法）。
        check("jsRemainder 提取尾随选择器",
              LegadoRuleEngine.jsRemainder("<js>\nlist.join('')\n</js>ul li a") ?? "",
              "ul li a")
        check("jsRemainder 无尾随段返回 nil",
              String(describing: LegadoRuleEngine.jsRemainder("<js>list.join('')</js>") == nil),
              "true")
        check("jsRemainder @js: 形式无尾随段",
              String(describing: LegadoRuleEngine.jsRemainder("@js:[1]") == nil),
              "true")
        check("jsBody 不受 jsRemainder 影响",
              LegadoRuleEngine.jsBody("<js>list.join('')</js>ul li a") ?? "",
              "list.join('')")

        // MARK: - 九宫格翻页区域

        do throws {
            let d = TapZoneSettings.default
            // 默认布局：左侧上一页、右侧下一页、上下中下一页、中间菜单。
            check("默认左上一页", d.action(for: .topLeft).rawValue, "上一页")
            check("默认左中上一页", d.action(for: .middleLeft).rawValue, "上一页")
            check("默认左下上一页", d.action(for: .bottomLeft).rawValue, "上一页")
            check("默认右中下一页", d.action(for: .middleRight).rawValue, "下一页")
            check("默认上中下一页", d.action(for: .topCenter).rawValue, "下一页")
            check("默认下中下一页", d.action(for: .bottomCenter).rawValue, "下一页")
            check("中间固定菜单", d.action(for: .center).rawValue, "菜单")

            // 坐标映射：3×3 均分，边界比例归属下一列/行。
            check("映射左上", d.zone(at: 0.1, ratioY: 0.1).rawValue, "topLeft")
            check("映射正中", d.zone(at: 0.5, ratioY: 0.5).rawValue, "center")
            check("映射右下", d.zone(at: 0.9, ratioY: 0.9).rawValue, "bottomRight")
            check("映射边界 1/3 归中列", d.zone(at: 1.0 / 3.0, ratioY: 0.1).rawValue, "topCenter")
            check("映射边界 2/3 归右列", d.zone(at: 2.0 / 3.0, ratioY: 0.5).rawValue, "middleRight")
            check("映射 0 值", d.zone(at: 0, ratioY: 0).rawValue, "topLeft")

            // 编辑：center 不可改。
            var edited = d
            edited.set(.menu, for: .topRight)
            edited.set(.none2, for: .bottomLeft)
            edited.set(.next, for: .center)
            check("编辑 topRight 生效", edited.action(for: .topRight).rawValue, "菜单")
            check("编辑 bottomLeft 生效", edited.action(for: .bottomLeft).rawValue, "无操作")
            check("center 不可修改", edited.action(for: .center).rawValue, "菜单")
            check("其他区域不受影响", edited.action(for: .middleLeft).rawValue, "上一页")

            // Codable roundtrip + 缺键兼容（旧配置无 tapZones 字段）。
            let encoder = JSONEncoder()
            let decoder = JSONDecoder()
            let data = try JSONEncoder().encode(edited)
            let restored = try JSONDecoder().decode(TapZoneSettings.self, from: data)
            check("Codable roundtrip topRight", restored.action(for: .topRight).rawValue, "菜单")
            check("Codable roundtrip bottomLeft", restored.action(for: .bottomLeft).rawValue, "无操作")

            // 缺失全部键 → 全部回落默认。
            let emptyJSON = Data("{}".utf8)
            let legacy = try decoder.decode(TapZoneSettings.self, from: emptyJSON)
            check("缺键回落默认 topLeft", legacy.action(for: .topLeft).rawValue, "上一页")
            check("缺键回落默认 bottomRight", legacy.action(for: .bottomRight).rawValue, "下一页")
        } catch {
            check("九宫格 Codable 测试异常", String(describing: error), "无")
        }

        // MARK: - 高级设置：性能配置模型与存储

        do {
            let d = ReaderPerformanceSettings.default
            check("默认搜索并发", String(d.searchConcurrency), "5")
            check("默认搜索超时", String(d.searchTimeout), "15")
            check("默认目录并发", String(d.catalogConcurrency), "3")
            check("默认目录超时", String(d.catalogTimeout), "20")
            check("默认正文并发", String(d.contentConcurrency), "2")
            check("默认正文超时", String(d.contentTimeout), "30")
            check("默认预缓存开关", String(d.preloadEnabled), "true")
            check("默认预缓存数量", String(d.preloadCount), "3")
            check("默认预缓存并发", String(d.preloadConcurrency), "1")
            check("默认漫画预缓存张数", String(d.comicPrefetchCount), "2")
            check("默认预取下一话", String(d.comicPrefetchNextChapter), "true")

            let suite = UserDefaults(suiteName: "reader.perf.tests")!
            suite.removePersistentDomain(forName: "reader.perf.tests")
            let store = ReaderPerformanceStore(defaults: suite)
            var s = store.settings
            s.searchConcurrency = 25          // 超上限，落盘时钳制由读取兜底
            s.contentTimeout = 500            // 超上限
            s.preloadCount = 0                // 0 = 关闭
            s.preloadEnabled = false
            store.settings = s
            let reloaded = store.settings
            check("搜索并发越界钳制", String(reloaded.searchConcurrency), "20")
            check("正文超时越界钳制", String(reloaded.contentTimeout), "120")
            check("预缓存 0 章保留", String(reloaded.preloadCount), "0")
            check("预缓存开关落盘", String(reloaded.preloadEnabled), "false")

            // 漫画预缓存：落盘、钳制、关闭语义
            var c = store.settings
            c.comicPrefetchCount = 3
            c.comicPrefetchNextChapter = false
            store.settings = c
            let comicReloaded = store.settings
            check("漫画预缓存张数落盘", String(comicReloaded.comicPrefetchCount), "3")
            check("漫画预取下一话落盘", String(comicReloaded.comicPrefetchNextChapter), "false")

            var over = store.settings
            over.comicPrefetchCount = 99     // 超上限
            store.settings = over
            check("漫画预缓存张数越界钳制", String(store.settings.comicPrefetchCount), "5")

            var zero = store.settings
            zero.comicPrefetchCount = 0      // 0 = 关闭，必须保留而不是回退默认
            store.settings = zero
            check("漫画预缓存 0 张保留（关闭）", String(store.settings.comicPrefetchCount), "0")

            // 损坏数据：键存在但值为 0 → 回退默认。
            suite.set(0, forKey: "reader.perf.searchConcurrency")
            check("损坏值回退默认", String(store.settings.searchConcurrency), "5")

            // 旧版 BookSourceRuntime 三键迁移：未设新键时继承旧值（独立 suite 验证迁移路径）。
            let legacy = UserDefaults(suiteName: "reader.perf.legacy")!
            legacy.removePersistentDomain(forName: "reader.perf.legacy")
            legacy.set(6, forKey: "booksource.runtime.threads")
            legacy.set(30, forKey: "booksource.runtime.timeout")
            legacy.set(4, forKey: "booksource.runtime.preload")
            let migrated = ReaderPerformanceStore(defaults: legacy).settings
            check("旧并发键迁移", String(migrated.searchConcurrency), "6")
            check("旧超时键迁移", String(migrated.searchTimeout), "30")
            check("正文超时取旧值与默认较大者", String(migrated.contentTimeout), "30")
            check("旧预缓存键迁移", String(migrated.preloadCount), "4")
            legacy.removePersistentDomain(forName: "reader.perf.legacy")

            // 恢复默认只重置本页面。
            var modified = ReaderPerformanceSettings.default
            modified.searchConcurrency = 12
            store.settings = modified
            store.resetToDefault()
            check("恢复默认后搜索并发复位", String(store.settings.searchConcurrency), "5")
        }

        // 并发闸门：真实异步任务下同时执行数不超过上限。
        do {
            let result = await gateRun(limit: 3)
            check("并发闸门峰值≤上限", String(result.peak), "3")
            check("并发闸门全部任务完成", String(result.completed), "30")
        }

        // ===== 21. 书海阁适配（分类分隔符 / 属性顺序 / @webjs / 付费）=====
    }
}
