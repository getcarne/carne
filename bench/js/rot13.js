var lo = "abcdefghijklmnopqrstuvwxyz";
var hi = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
var chunk = "";
for (var w = 0; w < 512; w++) chunk += "The quick brown fox jumps over the lazy dog 0123456789. ";
function rot13(s) {
    var out = "";
    for (var i = 0; i < s.length; i++) {
        var c = s.charCodeAt(i);
        if (c >= 97 && c <= 122) out += lo[(c - 97 + 13) % 26];
        else if (c >= 65 && c <= 90) out += hi[(c - 65 + 13) % 26];
        else out += s[i];
    }
    return out;
}
var acc = 0;
for (var r = 0; r < 200; r++) acc += rot13(chunk).length;
console.log(acc);
