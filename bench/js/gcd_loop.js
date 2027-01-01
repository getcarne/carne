function gcd(a, b) {
    while (b !== 0) {
        var t = a % b;
        a = b;
        b = t;
    }
    return a;
}
var acc = 0;
for (var i = 1; i <= 200000; i++) acc += gcd(i * 3 + 7, i * 5 + 11);
console.log(acc);
