function catalan(n) {
    if (n <= 1) return 1;
    var s = 0;
    for (var i = 0; i < n; i++) s += catalan(i) * catalan(n - 1 - i);
    return s;
}
console.log(catalan(14));
