var h = 2166136261;
for (var i = 0; i < 500000; i++) {
    h = h ^ (i & 255);
    h = (h * 16777619) >>> 0;
}
console.log(h);
