// Native-engine showcase: the `--native` subset (sync only, no
// `require`, no `std/*`). Runs identically on JavaScriptCore and with
// `carne run --native examples/native.js`.
//
// Covers user-defined classes (fields, statics, extends, super,
// private) on the `wires` lowering, the builtin class table
// (`Array`/`String`/`Math`/`Object`/`JSON` from `classlib`), and
// `try/catch/finally` with `Error` objects. Outputs are kept to the
// engine-neutral surface (error names and messages differ between
// engines, so the catch block asserts shape, not text).

// --- user-defined classes -------------------------------------------
class Animal {
  name = "unnamed";
  constructor(name) { this.name = name; }
  speak() { return this.name + " makes a sound"; }
  static kingdom() { return "Animalia"; }
}

class Dog extends Animal {
  static legs = 4;
  #treats = 0;
  constructor(name) { super(name); }
  speak() { return super.speak() + ": woof"; }
  giveTreat() { this.#treats = this.#treats + 1; }
  treats() { return this.#treats; }
}

const dog = new Dog("Rex");
console.log(dog.speak());
console.log(dog instanceof Dog);
console.log(dog instanceof Animal);
console.log(dog instanceof Object);
console.log(Dog.legs);
console.log(Animal.kingdom());
dog.giveTreat();
console.log("treats: " + dog.treats());

// --- builtin classes as data ----------------------------------------
const nums = [3, 1, 2];
console.log(nums.sort().join(","));
console.log([1, 2].concat([3], 4).join(","));
console.log("hello".toUpperCase() + "/" + "  padded  ".trim());
console.log("abc".includes("b"));
console.log(Math.floor(3.7) + "/" + Math.max(1, 9, 3));
console.log(Math.PI > 3);
console.log(Array.isArray(nums));
console.log(Object.keys({a: 1, b: 2}).join(","));
console.log(JSON.stringify({dog: dog.name, legs: Dog.legs}));
const cfg = JSON.parse('{"x": [10, 20]}');
console.log(cfg["x"][0]);
console.log(cfg["x"].length);

// --- try/catch/finally + Error objects -------------------------------
try {
  JSON.parse("nope");
  console.log("no throw?");
} catch (e) {
  console.log("caught: " + (e instanceof Error));
} finally {
  console.log("cleaned up");
}
console.log(new TypeError("bad") instanceof Error);
