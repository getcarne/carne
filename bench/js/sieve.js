function sieve(n) {
    var isPrime = [];
    for (var i = 0; i <= n; i++) isPrime.push(true);
    isPrime[0] = false;
    isPrime[1] = false;
    for (var i = 2; i * i <= n; i++) {
        if (isPrime[i]) {
            for (var j = i * i; j <= n; j += i) isPrime[j] = false;
        }
    }
    var count = 0;
    for (var k = 2; k <= n; k++) {
        if (isPrime[k]) count++;
    }
    return count;
}
console.log(sieve(500000));
