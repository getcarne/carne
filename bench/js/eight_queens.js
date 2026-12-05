var NQ = 10;
var board = [];
for (var i = 0; i < NQ; i++) board.push(-1);
var count = 0;
function safe(row, col) {
    for (var i = 0; i < row; i++) {
        var c = board[i];
        if (c === col) return false;
        if (c - i === col - row) return false;
        if (c + i === col + row) return false;
    }
    return true;
}
function solve(row) {
    if (row === NQ) { count++; return; }
    for (var col = 0; col < NQ; col++) {
        if (safe(row, col)) { board[row] = col; solve(row + 1); }
    }
}
solve(0);
console.log(count);
