var seed = 42;
function rand() {
    seed = (seed * 1103515245 + 12345) & 0x7fffffff;
    return seed;
}
var a = [];
for (var i = 0; i < 3000; i++) a.push(rand() % 100000);
function partition(lo, hi) {
    var mid = (lo + hi) >> 1;
    var pivot = a[mid];
    var t = a[mid];
    a[mid] = a[hi];
    a[hi] = t;
    var s = lo;
    for (var j = lo; j < hi; j++) {
        if (a[j] < pivot) {
            var u = a[s];
            a[s] = a[j];
            a[j] = u;
            s++;
        }
    }
    var v = a[s];
    a[s] = a[hi];
    a[hi] = v;
    return s;
}
function qsort(lo, hi) {
    if (lo < hi) {
        var p = partition(lo, hi);
        qsort(lo, p - 1);
        qsort(p + 1, hi);
    }
}
qsort(0, a.length - 1);
var chk = 0;
for (var k = 0; k < a.length; k++) chk = (chk + a[k]) | 0;
console.log(chk);
console.log(a[0]);
console.log(a[a.length - 1]);
