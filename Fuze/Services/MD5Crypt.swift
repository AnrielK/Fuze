import Foundation
import CryptoKit

/// Port Webshare autentizace ze `scc-admin/lib/webshare.js` (md5crypt + sha1).
///
/// Webshare přihlášení potřebuje `password = sha1hex( md5crypt(heslo, salt) )`,
/// kde `md5crypt` je klasický crypt(3) MD5 algoritmus. Salt se získá z
/// `POST /api/salt/`.
///
/// Korektnost portu ověřuje `selfTest()` proti referenčním vektorům
/// vygenerovaným ze stejného Node kódu (viz CTECI ve Fázi 4).
enum MD5Crypt {

    private static let ascii64 = Array(
        "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    )

    private static func to64(_ value: Int, _ n: Int) -> String {
        var v = value
        var r = ""
        for _ in 0..<n {
            r.append(ascii64[v & 0x3f])
            v >>= 6
        }
        return r
    }

    private static func md5(_ chunks: [Data]) -> [UInt8] {
        var h = Insecure.MD5()
        for c in chunks { h.update(data: c) }
        return Array(h.finalize())
    }

    /// Klasický md5crypt (crypt(3), `$1$`). Vrací řetězec `$1$salt$hash`.
    static func md5crypt(password: String, salt rawSalt: String) -> String {
        var salt = rawSalt
        if salt.hasPrefix("$1$") { salt = String(salt.dropFirst(3)) }
        salt = String(salt.prefix(8))

        let pw = Data(password.utf8)
        let sa = Data(salt.utf8)

        // alt = md5(pw + salt + pw)
        var final = md5([pw, sa, pw])

        // ctx = md5(pw + "$1$" + salt + …)
        var h = Insecure.MD5()
        h.update(data: pw)
        h.update(data: Data("$1$".utf8))
        h.update(data: sa)

        var i = pw.count
        while i > 0 {
            let take = min(i, 16)
            h.update(data: Data(final[0..<take]))
            i -= 16
        }

        i = pw.count
        while i > 0 {
            if i & 1 == 1 {
                h.update(data: Data([0]))
            } else {
                h.update(data: Data(pw.prefix(1)))
            }
            i >>= 1
        }
        final = Array(h.finalize())

        // 1000 rund promíchání
        for j in 0..<1000 {
            var c = Insecure.MD5()
            if j & 1 == 1 { c.update(data: pw) } else { c.update(data: Data(final)) }
            if j % 3 != 0 { c.update(data: sa) }
            if j % 7 != 0 { c.update(data: pw) }
            if j & 1 == 1 { c.update(data: Data(final)) } else { c.update(data: pw) }
            final = Array(c.finalize())
        }

        let b = final.map { Int($0) }
        var out = "$1$" + salt + "$"
        out += to64((b[0] << 16) | (b[6] << 8) | b[12], 4)
        out += to64((b[1] << 16) | (b[7] << 8) | b[13], 4)
        out += to64((b[2] << 16) | (b[8] << 8) | b[14], 4)
        out += to64((b[3] << 16) | (b[9] << 8) | b[15], 4)
        out += to64((b[4] << 16) | (b[10] << 8) | b[5], 4)
        out += to64(b[11], 2)
        return out
    }

    /// Heslo připravené pro Webshare `/login/` = sha1hex(md5crypt(heslo, salt)).
    static func webshareHashedPassword(password: String, salt: String) -> String {
        let crypt = md5crypt(password: password, salt: salt)
        let digest = Insecure.SHA1.hash(data: Data(crypt.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

#if DEBUG
extension MD5Crypt {
    /// Ověření portu proti referenčním vektorům z Node (scc-admin/lib/webshare.js).
    /// Zavolej např. z testu nebo dočasně při startu; musí vrátit `true`.
    static func selfTest() -> Bool {
        let cases: [(pass: String, salt: String, expected: String)] = [
            ("heslo123", "abcdefgh",    "87612c5207c8d0d588d2726777da76c618c2d50b"),
            ("P@ssw0rd", "$1$Zx9KqL2m", "2810a38459ac6c08d67754bd4be19e25030b57be"),
            ("a",        "12345678",    "07fb74a1832cfe6fe30e864c611595ccfc81f32b"),
        ]
        for c in cases {
            let got = webshareHashedPassword(password: c.pass, salt: c.salt)
            if got != c.expected {
                assertionFailure("MD5Crypt selhal pro '\(c.pass)'/'\(c.salt)': \(got) != \(c.expected)")
                return false
            }
        }
        return true
    }
}
#endif
