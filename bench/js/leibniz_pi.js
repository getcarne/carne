var s = 0;
var sign = 1;
for (var i = 0; i < 3000000; i++) {
    s += sign / (2 * i + 1);
    sign = -sign;
}
console.log(s * 4);
