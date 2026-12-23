#+vet explicit-allocators
package libs

// Canonical name and virtual source path for Mimir's built-in Core ES + DOM prelude.
BUILTIN_CORE_PRELUDE_NAME :: "mimir.prelude"
BUILTIN_CORE_PRELUDE_PATH :: "<mimir:prelude.d.ts>"

// Compact, high-signal built-in Core ES + DOM TypeScript declaration prelude.
// Enables fast zero-I/O typechecking when no external `lib.*.d.ts` directory is configured.
BUILTIN_CORE_PRELUDE_DTS :: `
// --- Primitive Keys & Intrinsic Utility Types ---

type PropertyKey = string | number | symbol;

type Partial<T> = { [P in keyof T]?: T[P] };
type Required<T> = { [P in keyof T]-?: T[P] };
type Readonly<T> = { readonly [P in keyof T]: T[P] };
type Pick<T, K extends keyof T> = { [P in K]: T[P] };
type Record<K extends keyof any, T> = { [P in K]: T };
type Exclude<T, U> = T extends U ? never : T;
type Extract<T, U> = T extends U ? T : never;
type Omit<T, K extends keyof any> = Pick<T, Exclude<keyof T, K>>;
type NonNullable<T> = T & {};

type Parameters<T extends (...args: any) => any> = T extends (...args: infer P) => any ? P : never;
type ConstructorParameters<T extends abstract new (...args: any) => any> = T extends abstract new (...args: infer P) => any ? P : never;
type ReturnType<T extends (...args: any) => any> = T extends (...args: any) => infer R ? R : any;
type InstanceType<T extends abstract new (...args: any) => any> = T extends abstract new (...args: any) => infer R ? R : any;
interface ThisType<T> {}

type NoInfer<T> = intrinsic;
type Uppercase<S extends string> = intrinsic;
type Lowercase<S extends string> = intrinsic;
type Capitalize<S extends string> = intrinsic;
type Uncapitalize<S extends string> = intrinsic;

type Awaited<T> =
	T extends null | undefined ? T :
	T extends object & { then(onfulfilled: infer F, ...args: infer _): any } ?
		F extends ((value: infer V, ...args: infer _) => any) ? Awaited<V> : never :
	T;

type Tuple<T extends readonly any[] = any[]> = T;
type WeakKey = object | symbol;

// --- Core Object, Function, Primitives ---

interface PropertyDescriptor {
	configurable?: boolean;
	enumerable?: boolean;
	value?: any;
	writable?: boolean;
	get?(): any;
	set?(v: any): void;
}

interface PropertyDescriptorMap {
	[key: PropertyKey]: PropertyDescriptor;
}

interface Object {
	constructor: Function;
	toString(): string;
	toLocaleString(): string;
	valueOf(): Object;
	hasOwnProperty(v: PropertyKey): boolean;
	isPrototypeOf(v: Object): boolean;
	propertyIsEnumerable(v: PropertyKey): boolean;
}

interface ObjectConstructor {
	new (value?: any): Object;
	(): any;
	(value: any): any;
	readonly prototype: Object;
	getPrototypeOf(o: any): any;
	setPrototypeOf(o: any, proto: object | null): any;
	create(o: object | null, properties?: PropertyDescriptorMap & ThisType<any>): any;
	defineProperty<T>(o: T, p: PropertyKey, attributes: PropertyDescriptor & ThisType<any>): T;
	keys(o: object): string[];
	values<T>(o: { [s: string]: T } | ArrayLike<T>): T[];
	values(o: {}): any[];
	entries<T>(o: { [s: string]: T } | ArrayLike<T>): [string, T][];
	entries(o: {}): [string, any][];
	fromEntries<T = any>(entries: Iterable<readonly [PropertyKey, T]>): { [k: string]: T };
	assign<T extends {}, U>(target: T, source: U): T & U;
	assign<T extends {}, U, V>(target: T, source1: U, source2: V): T & U & V;
	assign(target: object, ...sources: any[]): any;
	freeze<T extends Function>(f: T): T;
	freeze<T>(o: T): Readonly<T>;
	is(value1: any, value2: any): boolean;
	hasOwn(o: object, v: PropertyKey): boolean;
}
declare var Object: ObjectConstructor;

interface Function {
	apply(this: Function, thisArg: any, argArray?: any): any;
	call(this: Function, thisArg: any, ...argArray: any[]): any;
	bind(this: Function, thisArg: any, ...argArray: any[]): any;
	toString(): string;
	prototype: any;
	readonly length: number;
	readonly name: string;
}

interface FunctionConstructor {
	new (...args: string[]): Function;
	(...args: string[]): Function;
	readonly prototype: Function;
}
declare var Function: FunctionConstructor;

interface CallableFunction extends Function {
	apply<T, R>(this: (this: T) => R, thisArg: T): R;
	apply<T, A extends any[], R>(this: (this: T, ...args: A) => R, thisArg: T, args: A): R;
	call<T, A extends any[], R>(this: (this: T, ...args: A) => R, thisArg: T, ...args: A): R;
	bind<T>(this: T, thisArg: any): OmitThisParameter<T>;
}

type OmitThisParameter<T> = unknown extends ThisParameterType<T> ? T : T extends (...args: infer A) => infer R ? (...args: A) => R : T;
type ThisParameterType<T> = T extends (this: infer U, ...args: never) => any ? U : unknown;

interface NewableFunction extends Function {
	apply<T>(this: new () => T, thisArg: T): void;
	apply<T, A extends any[]>(this: new (...args: A) => T, thisArg: T, args: A): void;
	call<T, A extends any[]>(this: new (...args: A) => T, thisArg: T, ...args: A): void;
	bind<T>(this: T, thisArg: any): T;
}

interface IArguments {
	[index: number]: any;
	length: number;
	callee: Function;
	[Symbol.iterator](): IterableIterator<any>;
}

interface String {
	readonly length: number;
	readonly [index: number]: string;
	toString(): string;
	valueOf(): string;
	charAt(pos: number): string;
	charCodeAt(index: number): number;
	codePointAt(pos: number): number | undefined;
	concat(...strings: string[]): string;
	indexOf(searchString: string, position?: number): number;
	lastIndexOf(searchString: string, position?: number): number;
	includes(searchString: string, position?: number): boolean;
	startsWith(searchString: string, position?: number): boolean;
	endsWith(searchString: string, endPosition?: number): boolean;
	slice(start?: number, end?: number): string;
	substring(start: number, end?: number): string;
	split(splitter: string | RegExp, limit?: number): string[];
	match(matcher: string | RegExp): RegExpMatchArray | null;
	replace(searchValue: string | RegExp, replaceValue: string): string;
	replace(searchValue: string | RegExp, replacer: (substring: string, ...args: any[]) => string): string;
	replaceAll(searchValue: string | RegExp, replaceValue: string): string;
	replaceAll(searchValue: string | RegExp, replacer: (substring: string, ...args: any[]) => string): string;
	search(regexp: string | RegExp): number;
	toLowerCase(): string;
	toUpperCase(): string;
	trim(): string;
	trimStart(): string;
	trimEnd(): string;
	padStart(maxLength: number, fillString?: string): string;
	padEnd(maxLength: number, fillString?: string): string;
	repeat(count: number): string;
	at(index: number): string | undefined;
	localeCompare(that: string): number;
	[Symbol.iterator](): IterableIterator<string>;
}

interface StringConstructor {
	new (value?: any): String;
	(value?: any): string;
	readonly prototype: String;
	fromCharCode(...codes: number[]): string;
	fromCodePoint(...codePoints: number[]): string;
	raw(template: { raw: readonly string[] | ArrayLike<string> }, ...substitutions: any[]): string;
}
declare var String: StringConstructor;

interface Boolean {
	valueOf(): boolean;
}

interface BooleanConstructor {
	new (value?: any): Boolean;
	<T>(value?: T): boolean;
	readonly prototype: Boolean;
}
declare var Boolean: BooleanConstructor;

interface Number {
	toString(radix?: number): string;
	toFixed(fractionDigits?: number): string;
	toExponential(fractionDigits?: number): string;
	toPrecision(precision?: number): string;
	valueOf(): number;
}

interface NumberConstructor {
	new (value?: any): Number;
	(value?: any): number;
	readonly prototype: Number;
	readonly MAX_VALUE: number;
	readonly MIN_VALUE: number;
	readonly NaN: number;
	readonly NEGATIVE_INFINITY: number;
	readonly POSITIVE_INFINITY: number;
	readonly MAX_SAFE_INTEGER: number;
	readonly MIN_SAFE_INTEGER: number;
	readonly EPSILON: number;
	isFinite(number: unknown): boolean;
	isInteger(number: unknown): boolean;
	isNaN(number: unknown): boolean;
	isSafeInteger(number: unknown): boolean;
	parseFloat(string: string): number;
	parseInt(string: string, radix?: number): number;
}
declare var Number: NumberConstructor;

interface Symbol {
	toString(): string;
	valueOf(): symbol;
	readonly description: string | undefined;
	readonly [Symbol.toStringTag]: string;
}

interface SymbolConstructor {
	readonly prototype: Symbol;
	(description?: string | number): symbol;
	for(key: string): symbol;
	keyFor(sym: symbol): string | undefined;
	readonly iterator: unique symbol;
	readonly asyncIterator: unique symbol;
	readonly hasInstance: unique symbol;
	readonly toPrimitive: unique symbol;
	readonly toStringTag: unique symbol;
	readonly dispose: unique symbol;
	readonly asyncDispose: unique symbol;
}
declare var Symbol: SymbolConstructor;

interface BigInt {
	toString(radix?: number): string;
	toLocaleString(): string;
	valueOf(): bigint;
	readonly [Symbol.toStringTag]: "BigInt";
}

interface BigIntConstructor {
	(value: bigint | boolean | number | string): bigint;
	readonly prototype: BigInt;
	asIntN(bits: number, int: bigint): bigint;
	asUintN(bits: number, int: bigint): bigint;
}
declare var BigInt: BigIntConstructor;

interface RegExpMatchArray extends Array<string> {
	index?: number;
	input?: string;
	groups?: { [key: string]: string };
}

interface RegExpExecArray extends Array<string> {
	index: number;
	input: string;
	groups?: { [key: string]: string };
}

interface RegExp {
	exec(string: string): RegExpExecArray | null;
	test(string: string): boolean;
	readonly source: string;
	readonly global: boolean;
	readonly ignoreCase: boolean;
	readonly multiline: boolean;
	readonly flags: string;
	lastIndex: number;
}

interface RegExpConstructor {
	new (pattern: RegExp | string, flags?: string): RegExp;
	(pattern: RegExp | string, flags?: string): RegExp;
	readonly prototype: RegExp;
}
declare var RegExp: RegExpConstructor;

interface Date {
	toString(): string;
	toDateString(): string;
	toTimeString(): string;
	toISOString(): string;
	toUTCString(): string;
	toJSON(key?: any): string;
	valueOf(): number;
	getTime(): number;
	getFullYear(): number;
	getMonth(): number;
	getDate(): number;
	getDay(): number;
	getHours(): number;
	getMinutes(): number;
	getSeconds(): number;
	getMilliseconds(): number;
	setTime(time: number): number;
}

interface DateConstructor {
	new (): Date;
	new (value: number | string | Date): Date;
	new (year: number, monthIndex: number, date?: number, hours?: number, minutes?: number, seconds?: number, ms?: number): Date;
	(): string;
	readonly prototype: Date;
	parse(s: string): number;
	UTC(year: number, monthIndex: number, date?: number, hours?: number, minutes?: number, seconds?: number, ms?: number): number;
	now(): number;
}
declare var Date: DateConstructor;

interface ErrorOptions {
	cause?: unknown;
}

interface Error {
	name: string;
	message: string;
	stack?: string;
	cause?: unknown;
}

interface ErrorConstructor {
	new (message?: string, options?: ErrorOptions): Error;
	(message?: string, options?: ErrorOptions): Error;
	readonly prototype: Error;
}
declare var Error: ErrorConstructor;
declare var TypeError: ErrorConstructor;
declare var RangeError: ErrorConstructor;
declare var SyntaxError: ErrorConstructor;
declare var ReferenceError: ErrorConstructor;

// --- Iterables, Arrays, Promises, Collections ---

interface ArrayLike<T> {
	readonly length: number;
	readonly [n: number]: T;
}

interface IteratorYieldResult<TYield> {
	done?: false;
	value: TYield;
}

interface IteratorReturnResult<TReturn> {
	done: true;
	value: TReturn;
}

type IteratorResult<T, TReturn = any> = IteratorYieldResult<T> | IteratorReturnResult<TReturn>;

interface Iterator<T, TReturn = any, TNext = any> {
	next(): IteratorResult<T, TReturn>;
	next(value: TNext): IteratorResult<T, TReturn>;
	return?(value?: TReturn): IteratorResult<T, TReturn>;
	throw?(e?: any): IteratorResult<T, TReturn>;
}

interface Iterable<T> {
	[Symbol.iterator](): Iterator<T>;
}

interface IterableIterator<T> extends Iterator<T> {
	[Symbol.iterator](): IterableIterator<T>;
}

interface Generator<T = unknown, TReturn = any, TNext = any> extends Iterator<T, TReturn, TNext> {
	next(): IteratorResult<T, TReturn>;
	next(value: TNext): IteratorResult<T, TReturn>;
	return(value: TReturn): IteratorResult<T, TReturn>;
	throw(e: any): IteratorResult<T, TReturn>;
	[Symbol.iterator](): Generator<T, TReturn, TNext>;
}

interface AsyncIterator<T, TReturn = any, TNext = any> {
	next(): Promise<IteratorResult<T, TReturn>>;
	next(value: TNext): Promise<IteratorResult<T, TReturn>>;
	return?(value?: TReturn | PromiseLike<TReturn>): Promise<IteratorResult<T, TReturn>>;
	throw?(e?: any): Promise<IteratorResult<T, TReturn>>;
}

interface AsyncIterable<T> {
	[Symbol.asyncIterator](): AsyncIterator<T>;
}

interface AsyncIterableIterator<T> extends AsyncIterator<T> {
	[Symbol.asyncIterator](): AsyncIterableIterator<T>;
}

interface AsyncGenerator<T = unknown, TReturn = any, TNext = any> extends AsyncIterator<T, TReturn, TNext> {
	next(): Promise<IteratorResult<T, TReturn>>;
	next(value: TNext): Promise<IteratorResult<T, TReturn>>;
	return(value: TReturn | PromiseLike<TReturn>): Promise<IteratorResult<T, TReturn>>;
	throw(e: any): Promise<IteratorResult<T, TReturn>>;
	[Symbol.asyncIterator](): AsyncGenerator<T, TReturn, TNext>;
}

interface Disposable {
	[Symbol.dispose](): void;
}

interface AsyncDisposable {
	[Symbol.asyncDispose](): PromiseLike<void>;
}

interface ConcatArray<T> {
	readonly length: number;
	readonly [n: number]: T;
	join(separator?: string): string;
	slice(start?: number, end?: number): T[];
}

interface TemplateStringsArray extends ReadonlyArray<string> {
	readonly raw: readonly string[];
}

type FlatArray<Arr, Depth extends number> =
	Depth extends 0 ? Arr :
	Arr extends ReadonlyArray<infer InnerArr> ? FlatArray<InnerArr, [0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20][Depth]> :
	Arr;

interface ReadonlyArray<T> {
	readonly length: number;
	readonly [n: number]: T;
	toString(): string;
	concat(...items: ConcatArray<T>[]): T[];
	concat(...items: (T | ConcatArray<T>)[]): T[];
	join(separator?: string): string;
	slice(start?: number, end?: number): T[];
	indexOf(searchElement: T, fromIndex?: number): number;
	lastIndexOf(searchElement: T, fromIndex?: number): number;
	includes(searchElement: T, fromIndex?: number): boolean;
	every<S extends T>(predicate: (value: T, index: number, array: readonly T[]) => value is S, thisArg?: any): this is readonly S[];
	every(predicate: (value: T, index: number, array: readonly T[]) => unknown, thisArg?: any): boolean;
	some(predicate: (value: T, index: number, array: readonly T[]) => unknown, thisArg?: any): boolean;
	forEach(callbackfn: (value: T, index: number, array: readonly T[]) => void, thisArg?: any): void;
	map<U>(callbackfn: (value: T, index: number, array: readonly T[]) => U, thisArg?: any): U[];
	filter<S extends T>(predicate: (value: T, index: number, array: readonly T[]) => value is S, thisArg?: any): S[];
	filter(predicate: (value: T, index: number, array: readonly T[]) => unknown, thisArg?: any): T[];
	reduce(callbackfn: (previousValue: T, currentValue: T, currentIndex: number, array: readonly T[]) => T): T;
	reduce(callbackfn: (previousValue: T, currentValue: T, currentIndex: number, array: readonly T[]) => T, initialValue: T): T;
	reduce<U>(callbackfn: (previousValue: U, currentValue: T, currentIndex: number, array: readonly T[]) => U, initialValue: U): U;
	reduceRight(callbackfn: (previousValue: T, currentValue: T, currentIndex: number, array: readonly T[]) => T): T;
	reduceRight(callbackfn: (previousValue: T, currentValue: T, currentIndex: number, array: readonly T[]) => T, initialValue: T): T;
	reduceRight<U>(callbackfn: (previousValue: U, currentValue: T, currentIndex: number, array: readonly T[]) => U, initialValue: U): U;
	find<S extends T>(predicate: (value: T, index: number, obj: readonly T[]) => value is S, thisArg?: any): S | undefined;
	find(predicate: (value: T, index: number, obj: readonly T[]) => unknown, thisArg?: any): T | undefined;
	findIndex(predicate: (value: T, index: number, obj: readonly T[]) => unknown, thisArg?: any): number;
	flat<D extends number = 1>(depth?: D): FlatArray<T, D>[];
	flatMap<U>(callback: (value: T, index: number, array: readonly T[]) => U | readonly U[], thisArg?: any): U[];
	at(index: number): T | undefined;
	entries(): IterableIterator<[number, T]>;
	keys(): IterableIterator<number>;
	values(): IterableIterator<T>;
	[Symbol.iterator](): IterableIterator<T>;
}

interface Array<T> {
	length: number;
	[n: number]: T;
	toString(): string;
	push(...items: T[]): number;
	pop(): T | undefined;
	shift(): T | undefined;
	unshift(...items: T[]): number;
	concat(...items: ConcatArray<T>[]): T[];
	concat(...items: (T | ConcatArray<T>)[]): T[];
	join(separator?: string): string;
	reverse(): T[];
	slice(start?: number, end?: number): T[];
	sort(compareFn?: (a: T, b: T) => number): this;
	splice(start: number, deleteCount?: number): T[];
	splice(start: number, deleteCount: number, ...items: T[]): T[];
	indexOf(searchElement: T, fromIndex?: number): number;
	lastIndexOf(searchElement: T, fromIndex?: number): number;
	includes(searchElement: T, fromIndex?: number): boolean;
	every<S extends T>(predicate: (value: T, index: number, array: T[]) => value is S, thisArg?: any): this is S[];
	every(predicate: (value: T, index: number, array: T[]) => unknown, thisArg?: any): boolean;
	some(predicate: (value: T, index: number, array: T[]) => unknown, thisArg?: any): boolean;
	forEach(callbackfn: (value: T, index: number, array: T[]) => void, thisArg?: any): void;
	map<U>(callbackfn: (value: T, index: number, array: T[]) => U, thisArg?: any): U[];
	filter<S extends T>(predicate: (value: T, index: number, array: T[]) => value is S, thisArg?: any): S[];
	filter(predicate: (value: T, index: number, array: T[]) => unknown, thisArg?: any): T[];
	reduce(callbackfn: (previousValue: T, currentValue: T, currentIndex: number, array: T[]) => T): T;
	reduce(callbackfn: (previousValue: T, currentValue: T, currentIndex: number, array: T[]) => T, initialValue: T): T;
	reduce<U>(callbackfn: (previousValue: U, currentValue: T, currentIndex: number, array: T[]) => U, initialValue: U): U;
	reduceRight(callbackfn: (previousValue: T, currentValue: T, currentIndex: number, array: T[]) => T): T;
	reduceRight(callbackfn: (previousValue: T, currentValue: T, currentIndex: number, array: T[]) => T, initialValue: T): T;
	reduceRight<U>(callbackfn: (previousValue: U, currentValue: T, currentIndex: number, array: T[]) => U, initialValue: U): U;
	find<S extends T>(predicate: (value: T, index: number, obj: T[]) => value is S, thisArg?: any): S | undefined;
	find(predicate: (value: T, index: number, obj: T[]) => unknown, thisArg?: any): T | undefined;
	findIndex(predicate: (value: T, index: number, obj: T[]) => unknown, thisArg?: any): number;
	flat<D extends number = 1>(depth?: D): FlatArray<T, D>[];
	flatMap<U>(callback: (value: T, index: number, array: T[]) => U | readonly U[], thisArg?: any): U[];
	fill(value: T, start?: number, end?: number): this;
	at(index: number): T | undefined;
	entries(): IterableIterator<[number, T]>;
	keys(): IterableIterator<number>;
	values(): IterableIterator<T>;
	[Symbol.iterator](): IterableIterator<T>;
}

interface ArrayConstructor {
	new (arrayLength?: number): any[];
	new <T>(arrayLength: number): T[];
	new <T>(...items: T[]): T[];
	(arrayLength?: number): any[];
	<T>(arrayLength: number): T[];
	<T>(...items: T[]): T[];
	readonly prototype: any[];
	isArray(arg: any): arg is any[];
	from<T>(arrayLike: ArrayLike<T> | Iterable<T>): T[];
	from<T, U>(arrayLike: ArrayLike<T> | Iterable<T>, mapfn: (v: T, k: number) => U, thisArg?: any): U[];
	of<T>(...items: T[]): T[];
}
declare var Array: ArrayConstructor;

interface PromiseLike<T> {
	then<TResult1 = T, TResult2 = never>(
		onfulfilled?: ((value: T) => TResult1 | PromiseLike<TResult1>) | undefined | null,
		onrejected?: ((reason: any) => TResult2 | PromiseLike<TResult2>) | undefined | null,
	): PromiseLike<TResult1 | TResult2>;
}

interface Promise<T> {
	then<TResult1 = T, TResult2 = never>(
		onfulfilled?: ((value: T) => TResult1 | PromiseLike<TResult1>) | undefined | null,
		onrejected?: ((reason: any) => TResult2 | PromiseLike<TResult2>) | undefined | null,
	): Promise<TResult1 | TResult2>;
	catch<TResult = never>(onrejected?: ((reason: any) => TResult | PromiseLike<TResult>) | undefined | null): Promise<T | TResult>;
	finally(onfinally?: (() => void) | undefined | null): Promise<T>;
	readonly [Symbol.toStringTag]: string;
}

interface PromiseFulfilledResult<T> {
	status: "fulfilled";
	value: T;
}

interface PromiseRejectedResult {
	status: "rejected";
	reason: any;
}

type PromiseSettledResult<T> = PromiseFulfilledResult<T> | PromiseRejectedResult;

interface PromiseConstructor {
	readonly prototype: Promise<any>;
	new <T>(executor: (resolve: (value: T | PromiseLike<T>) => void, reject: (reason?: any) => void) => void): Promise<T>;
	all<T extends readonly unknown[] | []>(values: T): Promise<{ -readonly [P in keyof T]: Awaited<T[P]> }>;
	all<T>(values: Iterable<T | PromiseLike<T>>): Promise<Awaited<T>[]>;
	allSettled<T extends readonly unknown[] | []>(values: T): Promise<{ -readonly [P in keyof T]: PromiseSettledResult<Awaited<T[P]>> }>;
	allSettled<T>(values: Iterable<T | PromiseLike<T>>): Promise<PromiseSettledResult<Awaited<T>>[]>;
	race<T>(values: Iterable<T | PromiseLike<T>>): Promise<Awaited<T>>;
	any<T>(values: Iterable<T | PromiseLike<T>>): Promise<Awaited<T>>;
	reject<T = never>(reason?: any): Promise<T>;
	resolve(): Promise<void>;
	resolve<T>(value: T): Promise<Awaited<T>>;
	resolve<T>(value: T | PromiseLike<T>): Promise<Awaited<T>>;
}
declare var Promise: PromiseConstructor;

interface ReadonlyMap<K, V> {
	forEach(callbackfn: (value: V, key: K, map: ReadonlyMap<K, V>) => void, thisArg?: any): void;
	get(key: K): V | undefined;
	has(key: K): boolean;
	readonly size: number;
	entries(): IterableIterator<[K, V]>;
	keys(): IterableIterator<K>;
	values(): IterableIterator<V>;
	[Symbol.iterator](): IterableIterator<[K, V]>;
}

interface Map<K, V> {
	clear(): void;
	delete(key: K): boolean;
	forEach(callbackfn: (value: V, key: K, map: Map<K, V>) => void, thisArg?: any): void;
	get(key: K): V | undefined;
	has(key: K): boolean;
	set(key: K, value: V): this;
	readonly size: number;
	entries(): IterableIterator<[K, V]>;
	keys(): IterableIterator<K>;
	values(): IterableIterator<V>;
	[Symbol.iterator](): IterableIterator<[K, V]>;
}

interface MapConstructor {
	new (): Map<any, any>;
	new <K, V>(entries?: readonly (readonly [K, V])[] | null): Map<K, V>;
	new <K, V>(iterable?: Iterable<readonly [K, V]> | null): Map<K, V>;
	readonly prototype: Map<any, any>;
}
declare var Map: MapConstructor;

interface ReadonlySet<T> {
	forEach(callbackfn: (value: T, value2: T, set: ReadonlySet<T>) => void, thisArg?: any): void;
	has(value: T): boolean;
	readonly size: number;
	entries(): IterableIterator<[T, T]>;
	keys(): IterableIterator<T>;
	values(): IterableIterator<T>;
	[Symbol.iterator](): IterableIterator<T>;
}

interface Set<T> {
	add(value: T): this;
	clear(): void;
	delete(value: T): boolean;
	forEach(callbackfn: (value: T, value2: T, set: Set<T>) => void, thisArg?: any): void;
	has(value: T): boolean;
	readonly size: number;
	entries(): IterableIterator<[T, T]>;
	keys(): IterableIterator<T>;
	values(): IterableIterator<T>;
	[Symbol.iterator](): IterableIterator<T>;
}

interface SetConstructor {
	new <T = any>(values?: readonly T[] | Iterable<T> | null): Set<T>;
	readonly prototype: Set<any>;
}
declare var Set: SetConstructor;

interface WeakMap<K extends WeakKey, V> {
	delete(key: K): boolean;
	get(key: K): V | undefined;
	has(key: K): boolean;
	set(key: K, value: V): this;
}

interface WeakMapConstructor {
	new <K extends WeakKey = WeakKey, V = any>(entries?: readonly [K, V][] | null): WeakMap<K, V>;
	readonly prototype: WeakMap<WeakKey, any>;
}
declare var WeakMap: WeakMapConstructor;

interface WeakSet<T extends WeakKey> {
	add(value: T): this;
	delete(value: T): boolean;
	has(value: T): boolean;
}

interface WeakSetConstructor {
	new <T extends WeakKey = WeakKey>(values?: readonly T[] | null): WeakSet<T>;
	readonly prototype: WeakSet<WeakKey>;
}
declare var WeakSet: WeakSetConstructor;

// --- Global Built-ins & Minimal DOM ---

interface Math {
	readonly E: number;
	readonly LN10: number;
	readonly LN2: number;
	readonly PI: number;
	readonly SQRT2: number;
	abs(x: number): number;
	ceil(x: number): number;
	floor(x: number): number;
	max(...values: number[]): number;
	min(...values: number[]): number;
	pow(x: number, y: number): number;
	random(): number;
	round(x: number): number;
	sqrt(x: number): number;
	trunc(x: number): number;
	sign(x: number): number;
}
declare var Math: Math;

interface JSON {
	parse(text: string, reviver?: (this: any, key: string, value: any) => any): any;
	stringify(value: any, replacer?: ((this: any, key: string, value: any) => any) | (number | string)[] | null, space?: string | number): string;
}
declare var JSON: JSON;

interface Console {
	assert(condition?: boolean, ...data: any[]): void;
	clear(): void;
	debug(...data: any[]): void;
	error(...data: any[]): void;
	info(...data: any[]): void;
	log(...data: any[]): void;
	trace(...data: any[]): void;
	warn(...data: any[]): void;
}
declare var console: Console;

declare function parseInt(string: string, radix?: number): number;
declare function parseFloat(string: string): number;
declare function isNaN(number: number): boolean;
declare function isFinite(number: number): boolean;
declare function encodeURI(uri: string): string;
declare function decodeURI(encodedURI: string): string;
declare function encodeURIComponent(uriComponent: string | number | boolean): string;
declare function decodeURIComponent(encodedURIComponent: string): string;
declare function atob(data: string): string;
declare function btoa(data: string): string;
declare var NaN: number;
declare var Infinity: number;
declare var undefined: undefined;

declare function setTimeout(handler: (...args: any[]) => void, timeout?: number, ...args: any[]): number;
declare function clearTimeout(id?: number): void;
declare function setInterval(handler: (...args: any[]) => void, timeout?: number, ...args: any[]): number;
declare function clearInterval(id?: number): void;
declare function queueMicrotask(callback: () => void): void;
declare function structuredClone<T>(value: T): T;

interface Headers {
	append(name: string, value: string): void;
	delete(name: string): void;
	get(name: string): string | null;
	has(name: string): boolean;
	set(name: string, value: string): void;
	forEach(callbackfn: (value: string, key: string, parent: Headers) => void, thisArg?: any): void;
}
declare var Headers: {
	prototype: Headers;
	new (init?: Headers | string[][] | Record<string, string>): Headers;
};

interface Blob {
	readonly size: number;
	readonly type: string;
	text(): Promise<string>;
	slice(start?: number, end?: number, contentType?: string): Blob;
}
declare var Blob: {
	prototype: Blob;
	new (blobParts?: (string | Blob)[], options?: { type?: string }): Blob;
};

type FormDataEntryValue = string | Blob;

interface FormData {
	append(name: string, value: string | Blob, fileName?: string): void;
	delete(name: string): void;
	get(name: string): FormDataEntryValue | null;
	getAll(name: string): FormDataEntryValue[];
	has(name: string): boolean;
	set(name: string, value: string | Blob, fileName?: string): void;
	forEach(callbackfn: (value: FormDataEntryValue, key: string, parent: FormData) => void, thisArg?: any): void;
	entries(): IterableIterator<[string, FormDataEntryValue]>;
	keys(): IterableIterator<string>;
	values(): IterableIterator<FormDataEntryValue>;
	[Symbol.iterator](): IterableIterator<[string, FormDataEntryValue]>;
}
declare var FormData: {
	prototype: FormData;
	new (form?: HTMLElement): FormData;
};

interface RequestInit {
	method?: string;
	headers?: Headers | string[][] | Record<string, string>;
	body?: string | FormData | Blob | URLSearchParams | null;
	mode?: string;
	credentials?: string;
	signal?: AbortSignal | null;
}

interface AbortSignal extends EventTarget {
	readonly aborted: boolean;
	readonly reason: any;
	onabort: ((this: AbortSignal, ev: Event) => any) | null;
	throwIfAborted(): void;
}
declare var AbortSignal: {
	prototype: AbortSignal;
	new (): AbortSignal;
	abort(reason?: any): AbortSignal;
	timeout(milliseconds: number): AbortSignal;
};

interface AbortController {
	readonly signal: AbortSignal;
	abort(reason?: any): void;
}
declare var AbortController: {
	prototype: AbortController;
	new (): AbortController;
};

interface Request {
	readonly method: string;
	readonly url: string;
	readonly headers: Headers;
	readonly signal: AbortSignal;
	json(): Promise<any>;
	text(): Promise<string>;
	clone(): Request;
}
declare var Request: {
	prototype: Request;
	new (input: string | URL | Request, init?: RequestInit): Request;
};

interface ResponseInit {
	status?: number;
	statusText?: string;
	headers?: Headers | string[][] | Record<string, string>;
}

interface Response {
	readonly headers: Headers;
	readonly ok: boolean;
	readonly redirected: boolean;
	readonly status: number;
	readonly statusText: string;
	readonly url: string;
	json(): Promise<any>;
	text(): Promise<string>;
	clone(): Response;
}
declare var Response: {
	prototype: Response;
	new (body?: string | null, init?: ResponseInit): Response;
	json(data: any, init?: ResponseInit): Response;
};

declare function fetch(input: string | URL | Request, init?: RequestInit): Promise<Response>;

interface URLSearchParams {
	append(name: string, value: string): void;
	delete(name: string, value?: string): void;
	get(name: string): string | null;
	getAll(name: string): string[];
	has(name: string, value?: string): boolean;
	set(name: string, value: string): void;
	toString(): string;
	[Symbol.iterator](): IterableIterator<[string, string]>;
}
declare var URLSearchParams: {
	prototype: URLSearchParams;
	new (init?: string[][] | Record<string, string> | string | URLSearchParams): URLSearchParams;
};

interface URL {
	hash: string;
	host: string;
	hostname: string;
	href: string;
	readonly origin: string;
	pathname: string;
	port: string;
	protocol: string;
	search: string;
	readonly searchParams: URLSearchParams;
	toString(): string;
	toJSON(): string;
}
declare var URL: {
	prototype: URL;
	new (url: string | URL, base?: string | URL): URL;
};

interface EventInit {
	bubbles?: boolean;
	cancelable?: boolean;
	composed?: boolean;
}

interface Event {
	readonly bubbles: boolean;
	readonly cancelable: boolean;
	readonly currentTarget: EventTarget | null;
	readonly defaultPrevented: boolean;
	readonly target: EventTarget | null;
	readonly timeStamp: number;
	readonly type: string;
	preventDefault(): void;
	stopImmediatePropagation(): void;
	stopPropagation(): void;
}
declare var Event: {
	prototype: Event;
	new (type: string, eventInitDict?: EventInit): Event;
};

interface CustomEventInit<T = any> extends EventInit {
	detail?: T;
}

interface CustomEvent<T = any> extends Event {
	readonly detail: T;
}
declare var CustomEvent: {
	prototype: CustomEvent;
	new <T>(type: string, eventInitDict?: CustomEventInit<T>): CustomEvent<T>;
};

interface UIEvent extends Event {
	readonly detail: number;
	readonly view: Window | null;
}
declare var UIEvent: {
	prototype: UIEvent;
	new (type: string, eventInitDict?: EventInit): UIEvent;
};

interface MouseEvent extends UIEvent {
	readonly altKey: boolean;
	readonly button: number;
	readonly buttons: number;
	readonly clientX: number;
	readonly clientY: number;
	readonly ctrlKey: boolean;
	readonly metaKey: boolean;
	readonly movementX: number;
	readonly movementY: number;
	readonly offsetX: number;
	readonly offsetY: number;
	readonly pageX: number;
	readonly pageY: number;
	readonly relatedTarget: EventTarget | null;
	readonly screenX: number;
	readonly screenY: number;
	readonly shiftKey: boolean;
	readonly x: number;
	readonly y: number;
	getModifierState(keyArg: string): boolean;
}
declare var MouseEvent: {
	prototype: MouseEvent;
	new (type: string, eventInitDict?: EventInit): MouseEvent;
};

interface PointerEvent extends MouseEvent {
	readonly height: number;
	readonly isPrimary: boolean;
	readonly pointerId: number;
	readonly pointerType: string;
	readonly pressure: number;
	readonly tiltX: number;
	readonly tiltY: number;
	readonly width: number;
}
declare var PointerEvent: {
	prototype: PointerEvent;
	new (type: string, eventInitDict?: EventInit): PointerEvent;
};

interface WheelEvent extends MouseEvent {
	readonly deltaMode: number;
	readonly deltaX: number;
	readonly deltaY: number;
	readonly deltaZ: number;
}
declare var WheelEvent: {
	prototype: WheelEvent;
	new (type: string, eventInitDict?: EventInit): WheelEvent;
};

interface DragEvent extends MouseEvent {
	readonly dataTransfer: any;
}
declare var DragEvent: {
	prototype: DragEvent;
	new (type: string, eventInitDict?: EventInit): DragEvent;
};

interface KeyboardEvent extends UIEvent {
	readonly altKey: boolean;
	readonly code: string;
	readonly ctrlKey: boolean;
	readonly isComposing: boolean;
	readonly key: string;
	readonly location: number;
	readonly metaKey: boolean;
	readonly repeat: boolean;
	readonly shiftKey: boolean;
	getModifierState(keyArg: string): boolean;
}
declare var KeyboardEvent: {
	prototype: KeyboardEvent;
	new (type: string, eventInitDict?: EventInit): KeyboardEvent;
};

interface FocusEvent extends UIEvent {
	readonly relatedTarget: EventTarget | null;
}
declare var FocusEvent: {
	prototype: FocusEvent;
	new (type: string, eventInitDict?: EventInit): FocusEvent;
};

interface InputEvent extends UIEvent {
	readonly data: string | null;
	readonly inputType: string;
	readonly isComposing: boolean;
}
declare var InputEvent: {
	prototype: InputEvent;
	new (type: string, eventInitDict?: EventInit): InputEvent;
};

interface TouchEvent extends UIEvent {
	readonly altKey: boolean;
	readonly ctrlKey: boolean;
	readonly metaKey: boolean;
	readonly shiftKey: boolean;
}
declare var TouchEvent: {
	prototype: TouchEvent;
	new (type: string, eventInitDict?: EventInit): TouchEvent;
};

interface ClipboardEvent extends Event {
	readonly clipboardData: any;
}
declare var ClipboardEvent: {
	prototype: ClipboardEvent;
	new (type: string, eventInitDict?: EventInit): ClipboardEvent;
};

interface SubmitEvent extends Event {
	readonly submitter: HTMLElement | null;
}
declare var SubmitEvent: {
	prototype: SubmitEvent;
	new (type: string, eventInitDict?: EventInit): SubmitEvent;
};

interface ErrorEvent extends Event {
	readonly colno: number;
	readonly error: any;
	readonly filename: string;
	readonly lineno: number;
	readonly message: string;
}
declare var ErrorEvent: {
	prototype: ErrorEvent;
	new (type: string, eventInitDict?: EventInit): ErrorEvent;
};

interface MessageEvent<T = any> extends Event {
	readonly data: T;
	readonly lastEventId: string;
	readonly origin: string;
}
declare var MessageEvent: {
	prototype: MessageEvent;
	new <T>(type: string, eventInitDict?: EventInit): MessageEvent<T>;
};

interface HashChangeEvent extends Event {
	readonly newURL: string;
	readonly oldURL: string;
}
interface PopStateEvent extends Event {
	readonly state: any;
}
interface StorageEvent extends Event {
	readonly key: string | null;
	readonly newValue: string | null;
	readonly oldValue: string | null;
	readonly storageArea: Storage | null;
	readonly url: string;
}
interface TransitionEvent extends Event {
	readonly elapsedTime: number;
	readonly propertyName: string;
	readonly pseudoElement: string;
}
interface AnimationEvent extends Event {
	readonly animationName: string;
	readonly elapsedTime: number;
	readonly pseudoElement: string;
}

interface GlobalEventHandlersEventMap {
	"abort": UIEvent;
	"animationend": AnimationEvent;
	"animationiteration": AnimationEvent;
	"animationstart": AnimationEvent;
	"auxclick": MouseEvent;
	"beforeinput": InputEvent;
	"blur": FocusEvent;
	"change": Event;
	"click": MouseEvent;
	"contextmenu": MouseEvent;
	"copy": ClipboardEvent;
	"cut": ClipboardEvent;
	"dblclick": MouseEvent;
	"drag": DragEvent;
	"dragend": DragEvent;
	"dragenter": DragEvent;
	"dragleave": DragEvent;
	"dragover": DragEvent;
	"dragstart": DragEvent;
	"drop": DragEvent;
	"error": ErrorEvent;
	"focus": FocusEvent;
	"focusin": FocusEvent;
	"focusout": FocusEvent;
	"input": Event;
	"keydown": KeyboardEvent;
	"keypress": KeyboardEvent;
	"keyup": KeyboardEvent;
	"load": Event;
	"mousedown": MouseEvent;
	"mouseenter": MouseEvent;
	"mouseleave": MouseEvent;
	"mousemove": MouseEvent;
	"mouseout": MouseEvent;
	"mouseover": MouseEvent;
	"mouseup": MouseEvent;
	"paste": ClipboardEvent;
	"pointercancel": PointerEvent;
	"pointerdown": PointerEvent;
	"pointerenter": PointerEvent;
	"pointerleave": PointerEvent;
	"pointermove": PointerEvent;
	"pointerout": PointerEvent;
	"pointerover": PointerEvent;
	"pointerup": PointerEvent;
	"reset": Event;
	"resize": UIEvent;
	"scroll": Event;
	"select": Event;
	"submit": SubmitEvent;
	"touchcancel": TouchEvent;
	"touchend": TouchEvent;
	"touchmove": TouchEvent;
	"touchstart": TouchEvent;
	"transitionend": TransitionEvent;
	"transitionstart": TransitionEvent;
	"wheel": WheelEvent;
}

interface ElementEventMap {
	"fullscreenchange": Event;
	"fullscreenerror": Event;
}
interface HTMLElementEventMap extends ElementEventMap, GlobalEventHandlersEventMap {}
interface DocumentEventMap extends GlobalEventHandlersEventMap {
	"DOMContentLoaded": Event;
	"readystatechange": Event;
	"visibilitychange": Event;
}
interface WindowEventMap extends GlobalEventHandlersEventMap {
	"beforeunload": Event;
	"hashchange": HashChangeEvent;
	"message": MessageEvent;
	"offline": Event;
	"online": Event;
	"popstate": PopStateEvent;
	"storage": StorageEvent;
	"unload": Event;
}

interface EventListener {
	(evt: Event): void;
}

interface EventListenerObject {
	handleEvent(object: Event): void;
}

interface EventListenerOptions {
	capture?: boolean;
}

interface AddEventListenerOptions extends EventListenerOptions {
	once?: boolean;
	passive?: boolean;
	signal?: AbortSignal;
}

interface EventTarget {
	addEventListener(type: string, callback: EventListener | EventListenerObject | null, options?: AddEventListenerOptions | boolean): void;
	dispatchEvent(event: Event): boolean;
	removeEventListener(type: string, callback: EventListener | EventListenerObject | null, options?: EventListenerOptions | boolean): void;
}
declare var EventTarget: {
	prototype: EventTarget;
	new (): EventTarget;
};

interface NodeList {
	readonly length: number;
	readonly [index: number]: Node;
	item(index: number): Node | null;
	forEach(callbackfn: (value: Node, key: number, parent: NodeList) => void, thisArg?: any): void;
	[Symbol.iterator](): IterableIterator<Node>;
}

interface NodeListOf<TNode extends Node> extends NodeList {
	readonly length: number;
	readonly [index: number]: TNode;
	item(index: number): TNode;
	forEach(callbackfn: (value: TNode, key: number, parent: NodeListOf<TNode>) => void, thisArg?: any): void;
	entries(): IterableIterator<[number, TNode]>;
	keys(): IterableIterator<number>;
	values(): IterableIterator<TNode>;
	[Symbol.iterator](): IterableIterator<TNode>;
}

interface DOMRectReadOnly {
	readonly bottom: number;
	readonly height: number;
	readonly left: number;
	readonly right: number;
	readonly top: number;
	readonly width: number;
	readonly x: number;
	readonly y: number;
	toJSON(): any;
}

interface DOMRect extends DOMRectReadOnly {
	height: number;
	width: number;
	x: number;
	y: number;
}
declare var DOMRect: {
	prototype: DOMRect;
	new (x?: number, y?: number, width?: number, height?: number): DOMRect;
};

interface CSSStyleDeclaration {
	cssText: string;
	readonly length: number;
	getPropertyValue(property: string): string;
	removeProperty(property: string): string;
	setProperty(property: string, value: string | null, priority?: string): void;
	item(index: number): string;
	readonly [index: number]: string;
	color: string;
	backgroundColor: string;
	display: string;
	opacity: string;
	visibility: string;
	width: string;
	height: string;
	transform: string;
	transition: string;
	position: string;
	top: string;
	right: string;
	bottom: string;
	left: string;
	zIndex: string;
	pointerEvents: string;
	cursor: string;
	overflow: string;
	margin: string;
	padding: string;
	fontSize: string;
	fontWeight: string;
}
declare var CSSStyleDeclaration: {
	prototype: CSSStyleDeclaration;
	new (): CSSStyleDeclaration;
};

interface Node extends EventTarget {
	readonly childNodes: NodeList;
	readonly firstChild: Node | null;
	readonly lastChild: Node | null;
	readonly nextSibling: Node | null;
	readonly nodeName: string;
	readonly nodeType: number;
	readonly parentElement: HTMLElement | null;
	readonly parentNode: Node | null;
	textContent: string | null;
	appendChild<T extends Node>(node: T): T;
	removeChild<T extends Node>(child: T): T;
	cloneNode(deep?: boolean): Node;
}
declare var Node: {
	prototype: Node;
	new (): Node;
};

interface DocumentFragment extends Node {
	querySelector<K extends keyof HTMLElementTagNameMap>(selectors: K): HTMLElementTagNameMap[K] | null;
	querySelector<E extends Element = Element>(selectors: string): E | null;
	querySelectorAll<K extends keyof HTMLElementTagNameMap>(selectors: K): NodeListOf<HTMLElementTagNameMap[K]>;
	querySelectorAll<E extends Element = Element>(selectors: string): NodeListOf<E>;
}
declare var DocumentFragment: {
	prototype: DocumentFragment;
	new (): DocumentFragment;
};

interface ShadowRoot extends DocumentFragment {
	readonly host: Element;
	readonly mode: "open" | "closed";
	innerHTML: string;
}
declare var ShadowRoot: {
	prototype: ShadowRoot;
	new (): ShadowRoot;
};

interface DOMStringMap {
	[name: string]: string | undefined;
}
declare var DOMStringMap: {
	prototype: DOMStringMap;
	new (): DOMStringMap;
};

interface DOMTokenList {
	readonly length: number;
	value: string;
	readonly [index: number]: string;
	add(...tokens: string[]): void;
	contains(token: string): boolean;
	item(index: number): string | null;
	remove(...tokens: string[]): void;
	replace(token: string, newToken: string): boolean;
	toggle(token: string, force?: boolean): boolean;
	forEach(callbackfn: (value: string, key: number, parent: DOMTokenList) => void, thisArg?: any): void;
	[Symbol.iterator](): IterableIterator<string>;
}
declare var DOMTokenList: {
	prototype: DOMTokenList;
	new (): DOMTokenList;
};

interface Element extends Node {
	id: string;
	className: string;
	readonly classList: DOMTokenList;
	innerHTML: string;
	outerHTML: string;
	readonly localName: string;
	readonly tagName: string;
	readonly firstElementChild: Element | null;
	readonly lastElementChild: Element | null;
	readonly nextElementSibling: Element | null;
	readonly previousElementSibling: Element | null;
	getAttribute(qualifiedName: string): string | null;
	setAttribute(qualifiedName: string, value: string): void;
	removeAttribute(qualifiedName: string): void;
	hasAttribute(qualifiedName: string): boolean;
	toggleAttribute(qualifiedName: string, force?: boolean): boolean;
	matches(selectors: string): boolean;
	closest<K extends keyof HTMLElementTagNameMap>(selector: K): HTMLElementTagNameMap[K] | null;
	closest<E extends Element = Element>(selectors: string): E | null;
	getBoundingClientRect(): DOMRect;
	remove(): void;
	querySelector<K extends keyof HTMLElementTagNameMap>(selectors: K): HTMLElementTagNameMap[K] | null;
	querySelector<E extends Element = Element>(selectors: string): E | null;
	querySelectorAll<K extends keyof HTMLElementTagNameMap>(selectors: K): NodeListOf<HTMLElementTagNameMap[K]>;
	querySelectorAll<E extends Element = Element>(selectors: string): NodeListOf<E>;
	addEventListener<K extends keyof ElementEventMap>(type: K, listener: (this: Element, ev: ElementEventMap[K]) => any, options?: boolean | AddEventListenerOptions): void;
	addEventListener(type: string, listener: EventListener | EventListenerObject, options?: boolean | AddEventListenerOptions): void;
	removeEventListener<K extends keyof ElementEventMap>(type: K, listener: (this: Element, ev: ElementEventMap[K]) => any, options?: boolean | EventListenerOptions): void;
	removeEventListener(type: string, listener: EventListener | EventListenerObject, options?: boolean | EventListenerOptions): void;
}
declare var Element: {
	prototype: Element;
	new (): Element;
};

interface HTMLElement extends Element {
	readonly dataset: DOMStringMap;
	readonly style: CSSStyleDeclaration;
	dir: string;
	hidden: boolean;
	innerText: string;
	lang: string;
	tabIndex: number;
	title: string;
	click(): void;
	focus(): void;
	blur(): void;
	addEventListener<K extends keyof HTMLElementEventMap>(type: K, listener: (this: HTMLElement, ev: HTMLElementEventMap[K]) => any, options?: boolean | AddEventListenerOptions): void;
	addEventListener(type: string, listener: EventListener | EventListenerObject, options?: boolean | AddEventListenerOptions): void;
	removeEventListener<K extends keyof HTMLElementEventMap>(type: K, listener: (this: HTMLElement, ev: HTMLElementEventMap[K]) => any, options?: boolean | EventListenerOptions): void;
	removeEventListener(type: string, listener: EventListener | EventListenerObject, options?: boolean | EventListenerOptions): void;
}
declare var HTMLElement: {
	prototype: HTMLElement;
	new (): HTMLElement;
};

interface HTMLAnchorElement extends HTMLElement {
	download: string;
	href: string;
	rel: string;
	target: string;
}
declare var HTMLAnchorElement: { prototype: HTMLAnchorElement; new (): HTMLAnchorElement };

interface HTMLAreaElement extends HTMLElement {
	alt: string;
	href: string;
	target: string;
}
declare var HTMLAreaElement: { prototype: HTMLAreaElement; new (): HTMLAreaElement };

interface HTMLMediaElement extends HTMLElement {
	autoplay: boolean;
	controls: boolean;
	currentTime: number;
	readonly duration: number;
	loop: boolean;
	muted: boolean;
	readonly paused: boolean;
	src: string;
	volume: number;
	load(): void;
	pause(): void;
	play(): Promise<void>;
}
declare var HTMLMediaElement: { prototype: HTMLMediaElement; new (): HTMLMediaElement };

interface HTMLAudioElement extends HTMLMediaElement {}
declare var HTMLAudioElement: { prototype: HTMLAudioElement; new (): HTMLAudioElement };

interface HTMLBodyElement extends HTMLElement {}
declare var HTMLBodyElement: { prototype: HTMLBodyElement; new (): HTMLBodyElement };

interface HTMLBRElement extends HTMLElement {}
declare var HTMLBRElement: { prototype: HTMLBRElement; new (): HTMLBRElement };

interface HTMLButtonElement extends HTMLElement {
	disabled: boolean;
	readonly form: HTMLFormElement | null;
	name: string;
	type: string;
	value: string;
}
declare var HTMLButtonElement: { prototype: HTMLButtonElement; new (): HTMLButtonElement };

interface HTMLCanvasElement extends HTMLElement {
	height: number;
	width: number;
	getContext(contextId: string, options?: any): any;
	toDataURL(type?: string, quality?: any): string;
}
declare var HTMLCanvasElement: { prototype: HTMLCanvasElement; new (): HTMLCanvasElement };

interface HTMLDetailsElement extends HTMLElement {
	open: boolean;
}
declare var HTMLDetailsElement: { prototype: HTMLDetailsElement; new (): HTMLDetailsElement };

interface HTMLDialogElement extends HTMLElement {
	open: boolean;
	returnValue: string;
	close(returnValue?: string): void;
	show(): void;
	showModal(): void;
}
declare var HTMLDialogElement: { prototype: HTMLDialogElement; new (): HTMLDialogElement };

interface HTMLDivElement extends HTMLElement {}
declare var HTMLDivElement: { prototype: HTMLDivElement; new (): HTMLDivElement };

interface HTMLFieldSetElement extends HTMLElement {
	disabled: boolean;
	name: string;
}
declare var HTMLFieldSetElement: { prototype: HTMLFieldSetElement; new (): HTMLFieldSetElement };

interface HTMLFormElement extends HTMLElement {
	action: string;
	readonly elements: any;
	method: string;
	name: string;
	checkValidity(): boolean;
	reportValidity(): boolean;
	reset(): void;
	submit(): void;
}
declare var HTMLFormElement: { prototype: HTMLFormElement; new (): HTMLFormElement };

interface HTMLHeadElement extends HTMLElement {}
declare var HTMLHeadElement: { prototype: HTMLHeadElement; new (): HTMLHeadElement };

interface HTMLHeadingElement extends HTMLElement {}
declare var HTMLHeadingElement: { prototype: HTMLHeadingElement; new (): HTMLHeadingElement };

interface HTMLHRElement extends HTMLElement {}
declare var HTMLHRElement: { prototype: HTMLHRElement; new (): HTMLHRElement };

interface HTMLHtmlElement extends HTMLElement {}
declare var HTMLHtmlElement: { prototype: HTMLHtmlElement; new (): HTMLHtmlElement };

interface HTMLIFrameElement extends HTMLElement {
	readonly contentDocument: Document | null;
	readonly contentWindow: Window | null;
	height: string;
	name: string;
	src: string;
	srcdoc: string;
	width: string;
}
declare var HTMLIFrameElement: { prototype: HTMLIFrameElement; new (): HTMLIFrameElement };

interface HTMLImageElement extends HTMLElement {
	alt: string;
	readonly complete: boolean;
	height: number;
	loading: string;
	readonly naturalHeight: number;
	readonly naturalWidth: number;
	src: string;
	width: number;
}
declare var HTMLImageElement: { prototype: HTMLImageElement; new (): HTMLImageElement };

interface HTMLInputElement extends HTMLElement {
	checked: boolean;
	disabled: boolean;
	files: any;
	max: string;
	min: string;
	multiple: boolean;
	name: string;
	placeholder: string;
	readOnly: boolean;
	required: boolean;
	step: string;
	type: string;
	value: string;
	valueAsNumber: number;
	checkValidity(): boolean;
	reportValidity(): boolean;
	select(): void;
	setSelectionRange(start: number | null, end: number | null, direction?: string): void;
}
declare var HTMLInputElement: { prototype: HTMLInputElement; new (): HTMLInputElement };

interface HTMLLabelElement extends HTMLElement {
	readonly control: HTMLElement | null;
	htmlFor: string;
}
declare var HTMLLabelElement: { prototype: HTMLLabelElement; new (): HTMLLabelElement };

interface HTMLLegendElement extends HTMLElement {}
declare var HTMLLegendElement: { prototype: HTMLLegendElement; new (): HTMLLegendElement };

interface HTMLLIElement extends HTMLElement {
	value: number;
}
declare var HTMLLIElement: { prototype: HTMLLIElement; new (): HTMLLIElement };

interface HTMLLinkElement extends HTMLElement {
	href: string;
	rel: string;
	type: string;
}
declare var HTMLLinkElement: { prototype: HTMLLinkElement; new (): HTMLLinkElement };

interface HTMLMetaElement extends HTMLElement {
	content: string;
	name: string;
}
declare var HTMLMetaElement: { prototype: HTMLMetaElement; new (): HTMLMetaElement };

interface HTMLMeterElement extends HTMLElement {
	high: number;
	low: number;
	max: number;
	min: number;
	optimum: number;
	value: number;
}
declare var HTMLMeterElement: { prototype: HTMLMeterElement; new (): HTMLMeterElement };

interface HTMLOListElement extends HTMLElement {
	reversed: boolean;
	start: number;
}
declare var HTMLOListElement: { prototype: HTMLOListElement; new (): HTMLOListElement };

interface HTMLOptionElement extends HTMLElement {
	disabled: boolean;
	readonly index: number;
	label: string;
	selected: boolean;
	text: string;
	value: string;
}
declare var HTMLOptionElement: { prototype: HTMLOptionElement; new (): HTMLOptionElement };

interface HTMLParagraphElement extends HTMLElement {}
declare var HTMLParagraphElement: { prototype: HTMLParagraphElement; new (): HTMLParagraphElement };

interface HTMLPreElement extends HTMLElement {}
declare var HTMLPreElement: { prototype: HTMLPreElement; new (): HTMLPreElement };

interface HTMLProgressElement extends HTMLElement {
	max: number;
	readonly position: number;
	value: number;
}
declare var HTMLProgressElement: { prototype: HTMLProgressElement; new (): HTMLProgressElement };

interface HTMLQuoteElement extends HTMLElement {
	cite: string;
}
declare var HTMLQuoteElement: { prototype: HTMLQuoteElement; new (): HTMLQuoteElement };

interface HTMLScriptElement extends HTMLElement {
	async: boolean;
	defer: boolean;
	src: string;
	text: string;
	type: string;
}
declare var HTMLScriptElement: { prototype: HTMLScriptElement; new (): HTMLScriptElement };

interface HTMLSelectElement extends HTMLElement {
	disabled: boolean;
	length: number;
	multiple: boolean;
	name: string;
	required: boolean;
	selectedIndex: number;
	value: string;
}
declare var HTMLSelectElement: { prototype: HTMLSelectElement; new (): HTMLSelectElement };

interface HTMLSlotElement extends HTMLElement {
	name: string;
	assignedElements(options?: { flatten?: boolean }): Element[];
	assignedNodes(options?: { flatten?: boolean }): Node[];
}
declare var HTMLSlotElement: { prototype: HTMLSlotElement; new (): HTMLSlotElement };

interface HTMLSpanElement extends HTMLElement {}
declare var HTMLSpanElement: { prototype: HTMLSpanElement; new (): HTMLSpanElement };

interface HTMLStyleElement extends HTMLElement {
	disabled: boolean;
	media: string;
}
declare var HTMLStyleElement: { prototype: HTMLStyleElement; new (): HTMLStyleElement };

interface HTMLTableElement extends HTMLElement {}
declare var HTMLTableElement: { prototype: HTMLTableElement; new (): HTMLTableElement };

interface HTMLTableRowElement extends HTMLElement {
	readonly rowIndex: number;
	readonly sectionRowIndex: number;
}
declare var HTMLTableRowElement: { prototype: HTMLTableRowElement; new (): HTMLTableRowElement };

interface HTMLTableCellElement extends HTMLElement {
	readonly cellIndex: number;
	colSpan: number;
	rowSpan: number;
}
declare var HTMLTableCellElement: { prototype: HTMLTableCellElement; new (): HTMLTableCellElement };

interface HTMLTableSectionElement extends HTMLElement {}
declare var HTMLTableSectionElement: { prototype: HTMLTableSectionElement; new (): HTMLTableSectionElement };

interface HTMLTemplateElement extends HTMLElement {
	readonly content: DocumentFragment;
}
declare var HTMLTemplateElement: { prototype: HTMLTemplateElement; new (): HTMLTemplateElement };

interface HTMLTextAreaElement extends HTMLElement {
	cols: number;
	disabled: boolean;
	name: string;
	placeholder: string;
	readOnly: boolean;
	required: boolean;
	rows: number;
	value: string;
	select(): void;
}
declare var HTMLTextAreaElement: { prototype: HTMLTextAreaElement; new (): HTMLTextAreaElement };

interface HTMLTitleElement extends HTMLElement {
	text: string;
}
declare var HTMLTitleElement: { prototype: HTMLTitleElement; new (): HTMLTitleElement };

interface HTMLUListElement extends HTMLElement {}
declare var HTMLUListElement: { prototype: HTMLUListElement; new (): HTMLUListElement };

interface HTMLVideoElement extends HTMLMediaElement {
	height: number;
	poster: string;
	readonly videoHeight: number;
	readonly videoWidth: number;
	width: number;
}
declare var HTMLVideoElement: { prototype: HTMLVideoElement; new (): HTMLVideoElement };

interface HTMLElementTagNameMap {
	"a": HTMLAnchorElement;
	"area": HTMLAreaElement;
	"article": HTMLElement;
	"aside": HTMLElement;
	"audio": HTMLAudioElement;
	"b": HTMLElement;
	"blockquote": HTMLQuoteElement;
	"body": HTMLBodyElement;
	"br": HTMLBRElement;
	"button": HTMLButtonElement;
	"canvas": HTMLCanvasElement;
	"code": HTMLElement;
	"dd": HTMLElement;
	"del": HTMLElement;
	"details": HTMLDetailsElement;
	"dfn": HTMLElement;
	"dialog": HTMLDialogElement;
	"div": HTMLDivElement;
	"dl": HTMLElement;
	"dt": HTMLElement;
	"em": HTMLElement;
	"fieldset": HTMLFieldSetElement;
	"figcaption": HTMLElement;
	"figure": HTMLElement;
	"footer": HTMLElement;
	"form": HTMLFormElement;
	"h1": HTMLHeadingElement;
	"h2": HTMLHeadingElement;
	"h3": HTMLHeadingElement;
	"h4": HTMLHeadingElement;
	"h5": HTMLHeadingElement;
	"h6": HTMLHeadingElement;
	"head": HTMLHeadElement;
	"header": HTMLElement;
	"hr": HTMLHRElement;
	"html": HTMLHtmlElement;
	"i": HTMLElement;
	"iframe": HTMLIFrameElement;
	"img": HTMLImageElement;
	"input": HTMLInputElement;
	"ins": HTMLElement;
	"kbd": HTMLElement;
	"label": HTMLLabelElement;
	"legend": HTMLLegendElement;
	"li": HTMLLIElement;
	"link": HTMLLinkElement;
	"main": HTMLElement;
	"mark": HTMLElement;
	"meta": HTMLMetaElement;
	"meter": HTMLMeterElement;
	"nav": HTMLElement;
	"ol": HTMLOListElement;
	"option": HTMLOptionElement;
	"p": HTMLParagraphElement;
	"pre": HTMLPreElement;
	"progress": HTMLProgressElement;
	"q": HTMLQuoteElement;
	"s": HTMLElement;
	"samp": HTMLElement;
	"script": HTMLScriptElement;
	"section": HTMLElement;
	"select": HTMLSelectElement;
	"slot": HTMLSlotElement;
	"small": HTMLElement;
	"span": HTMLSpanElement;
	"strong": HTMLElement;
	"style": HTMLStyleElement;
	"sub": HTMLElement;
	"summary": HTMLElement;
	"sup": HTMLElement;
	"table": HTMLTableElement;
	"tbody": HTMLTableSectionElement;
	"td": HTMLTableCellElement;
	"template": HTMLTemplateElement;
	"textarea": HTMLTextAreaElement;
	"tfoot": HTMLTableSectionElement;
	"th": HTMLTableCellElement;
	"thead": HTMLTableSectionElement;
	"time": HTMLElement;
	"title": HTMLTitleElement;
	"tr": HTMLTableRowElement;
	"u": HTMLElement;
	"ul": HTMLUListElement;
	"var": HTMLElement;
	"video": HTMLVideoElement;
	"wbr": HTMLElement;
}

interface Storage {
	readonly length: number;
	clear(): void;
	getItem(key: string): string | null;
	key(index: number): string | null;
	removeItem(key: string): void;
	setItem(key: string, value: string): void;
	[name: string]: any;
}
declare var Storage: {
	prototype: Storage;
	new (): Storage;
};

interface Location {
	hash: string;
	host: string;
	hostname: string;
	href: string;
	readonly origin: string;
	pathname: string;
	port: string;
	protocol: string;
	search: string;
	assign(url: string | URL): void;
	reload(): void;
	replace(url: string | URL): void;
	toString(): string;
}
declare var Location: {
	prototype: Location;
	new (): Location;
};

interface History {
	readonly length: number;
	readonly state: any;
	back(): void;
	forward(): void;
	go(delta?: number): void;
	pushState(data: any, unused: string, url?: string | URL | null): void;
	replaceState(data: any, unused: string, url?: string | URL | null): void;
}
declare var History: {
	prototype: History;
	new (): History;
};

interface Navigator {
	readonly hardwareConcurrency: number;
	readonly language: string;
	readonly languages: readonly string[];
	readonly maxTouchPoints: number;
	readonly onLine: boolean;
	readonly userAgent: string;
}
declare var Navigator: {
	prototype: Navigator;
	new (): Navigator;
};

interface MediaQueryList extends EventTarget {
	readonly matches: boolean;
	readonly media: string;
}
declare var MediaQueryList: {
	prototype: MediaQueryList;
	new (): MediaQueryList;
};

interface Document extends Node {
	readonly activeElement: Element | null;
	readonly body: HTMLElement;
	cookie: string;
	readonly documentElement: HTMLElement;
	readonly head: HTMLElement;
	get location(): Location;
	set location(href: string);
	readonly readyState: "loading" | "interactive" | "complete";
	readonly visibilityState: "hidden" | "visible";
	title: string;
	createElement<K extends keyof HTMLElementTagNameMap>(tagName: K): HTMLElementTagNameMap[K];
	createElement(tagName: string): HTMLElement;
	createTextNode(data: string): Node;
	getElementById(elementId: string): HTMLElement | null;
	querySelector<K extends keyof HTMLElementTagNameMap>(selectors: K): HTMLElementTagNameMap[K] | null;
	querySelector<E extends Element = Element>(selectors: string): E | null;
	querySelectorAll<K extends keyof HTMLElementTagNameMap>(selectors: K): NodeListOf<HTMLElementTagNameMap[K]>;
	querySelectorAll<E extends Element = Element>(selectors: string): NodeListOf<E>;
	addEventListener<K extends keyof DocumentEventMap>(type: K, listener: (this: Document, ev: DocumentEventMap[K]) => any, options?: boolean | AddEventListenerOptions): void;
	addEventListener(type: string, listener: EventListener | EventListenerObject, options?: boolean | AddEventListenerOptions): void;
	removeEventListener<K extends keyof DocumentEventMap>(type: K, listener: (this: Document, ev: DocumentEventMap[K]) => any, options?: boolean | EventListenerOptions): void;
	removeEventListener(type: string, listener: EventListener | EventListenerObject, options?: boolean | EventListenerOptions): void;
}
declare var Document: {
	prototype: Document;
	new (): Document;
};

declare function requestAnimationFrame(callback: (time: number) => void): number;
declare function cancelAnimationFrame(handle: number): void;
declare function matchMedia(query: string): MediaQueryList;

interface Window extends EventTarget {
	readonly document: Document;
	readonly window: Window;
	readonly self: Window;
	readonly console: Console;
	get location(): Location;
	set location(href: string);
	readonly history: History;
	readonly navigator: Navigator;
	readonly localStorage: Storage;
	readonly sessionStorage: Storage;
	readonly innerWidth: number;
	readonly innerHeight: number;
	readonly devicePixelRatio: number;
	readonly scrollX: number;
	readonly scrollY: number;
	setTimeout: typeof setTimeout;
	clearTimeout: typeof clearTimeout;
	setInterval: typeof setInterval;
	clearInterval: typeof clearInterval;
	fetch: typeof fetch;
	requestAnimationFrame: typeof requestAnimationFrame;
	cancelAnimationFrame: typeof cancelAnimationFrame;
	matchMedia: typeof matchMedia;
	addEventListener<K extends keyof WindowEventMap>(type: K, listener: (this: Window, ev: WindowEventMap[K]) => any, options?: boolean | AddEventListenerOptions): void;
	addEventListener(type: string, listener: EventListener | EventListenerObject, options?: boolean | AddEventListenerOptions): void;
	removeEventListener<K extends keyof WindowEventMap>(type: K, listener: (this: Window, ev: WindowEventMap[K]) => any, options?: boolean | EventListenerOptions): void;
	removeEventListener(type: string, listener: EventListener | EventListenerObject, options?: boolean | EventListenerOptions): void;
}
declare var Window: {
	prototype: Window;
	new (): Window;
};

declare var document: Document;
declare var window: Window;
declare var location: Location;
declare var history: History;
declare var navigator: Navigator;
declare var localStorage: Storage;
declare var sessionStorage: Storage;
declare var globalThis: typeof globalThis;
`
