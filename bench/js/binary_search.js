var a = [];
for (var i = 0; i < 200000; i++) a.push(i * 2);
function bsearch(x) {
    var lo = 0;
    var hi = a.length - 1;
    while (lo <= hi) {
        var mid = (lo + hi) >> 1;
        var v = a[mid];
        if (v === x) return mid;
        if (v < x) lo = mid + 1;
        else hi = mid - 1;
    }
    return -1;
}
var hits = 0;
for (var q = 0; q < 40000; q++) {
    if (bsearch(q) >= 0) hits++;
}
console.log(hits);
