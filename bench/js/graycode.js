var acc = 0;
for (var i = 0; i < 2000000; i++) acc = (acc + (i ^ (i >> 1))) | 0;
console.log(acc);
