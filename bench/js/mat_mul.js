var N = 100;
var seed = 12345;
function rnd() {
    seed = (seed * 48271) % 2147483647;
    return (seed % 100) / 10;
}
var A = [];
var B = [];
for (var i = 0; i < N; i++) {
    var ra = [];
    var rb = [];
    for (var j = 0; j < N; j++) {
        ra.push(rnd());
        rb.push(rnd());
    }
    A.push(ra);
    B.push(rb);
}
var total = 0;
for (var i = 0; i < N; i++) {
    for (var j = 0; j < N; j++) {
        var s = 0;
        for (var k = 0; k < N; k++) s += A[i][k] * B[k][j];
        total += s;
    }
}
console.log(Math.round(total));
