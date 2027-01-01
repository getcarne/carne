var xs = 123456789;
function xrand() {
    xs = xs ^ (xs << 13);
    xs = xs ^ (xs >>> 17);
    xs = xs ^ (xs << 5);
    return (xs >>> 0) / 4294967296;
}
var inside = 0;
var M = 1000000;
for (var i = 0; i < M; i++) {
    var x = xrand();
    var y = xrand();
    if (x * x + y * y < 1) inside++;
}
console.log(inside);
