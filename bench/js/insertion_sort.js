var a = [];
for (var i = 1500; i > 0; i--) a.push(i);
function insertAt(k) {
    var key = a[k];
    var j = k - 1;
    while (j >= 0 && a[j] > key) {
        a[j + 1] = a[j];
        j--;
    }
    a[j + 1] = key;
}
for (var i = 1; i < a.length; i++) insertAt(i);
console.log(a[0]);
console.log(a[a.length - 1]);
