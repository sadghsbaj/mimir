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

interface TypedPropertyDescriptor<T> {
	enumerable?: boolean;
	configurable?: boolean;
	writable?: boolean;
	value?: T;
	get?: () => T;
	set?: (value: T) => void;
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
	getOwnPropertyDescriptor(o: any, p: PropertyKey): PropertyDescriptor | undefined;
	getOwnPropertyNames(o: any): string[];
	getOwnPropertySymbols(o: any): symbol[];
	create(o: object | null, properties?: PropertyDescriptorMap & ThisType<any>): any;
	defineProperty<T>(o: T, p: PropertyKey, attributes: PropertyDescriptor & ThisType<any>): T;
	defineProperties<T>(o: T, properties: PropertyDescriptorMap & ThisType<any>): T;
	seal<T>(o: T): T;
	freeze<T extends Function>(f: T): T;
	freeze<T extends { [idx: string]: U | null | undefined | object }, U extends string | bigint | number | boolean | symbol>(o: T): Readonly<T>;
	freeze<T>(o: T): Readonly<T>;
	preventExtensions<T>(o: T): T;
	isSealed(o: any): boolean;
	isFrozen(o: any): boolean;
	isExtensible(o: any): boolean;
	keys(o: object): string[];
	values<T>(o: { [s: string]: T } | ArrayLike<T>): T[];
	values(o: {}): any[];
	entries<T>(o: { [s: string]: T } | ArrayLike<T>): [string, T][];
	entries(o: {}): [string, any][];
	fromEntries<T = any>(entries: Iterable<readonly [PropertyKey, T]>): { [k: string]: T };
	fromEntries(entries: Iterable<readonly any[]>): any;
	assign<T extends {}, U>(target: T, source: U): T & U;
	assign<T extends {}, U, V>(target: T, source1: U, source2: V): T & U & V;
	assign(target: object, ...sources: any[]): any;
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
	matchAll(regexp: RegExp): IterableIterator<RegExpExecArray>;
	normalize(form?: "NFC" | "NFD" | "NFKC" | "NFKD" | (string & {})): string;
	replace(searchValue: string | RegExp, replaceValue: string): string;
	replace(searchValue: string | RegExp, replacer: (substring: string, ...args: any[]) => string): string;
	replaceAll(searchValue: string | RegExp, replaceValue: string): string;
	replaceAll(searchValue: string | RegExp, replacer: (substring: string, ...args: any[]) => string): string;
	replaceAll(searchValue: string | RegExp, replaceValue: string | ((substring: string, ...args: any[]) => string)): string;
	search(regexp: string | RegExp): number;
	toLowerCase(): string;
	toUpperCase(): string;
	toLocaleLowerCase(locales?: string | string[]): string;
	toLocaleUpperCase(locales?: string | string[]): string;
	trim(): string;
	trimStart(): string;
	trimEnd(): string;
	padStart(maxLength: number, fillString?: string): string;
	padEnd(maxLength: number, fillString?: string): string;
	repeat(count: number): string;
	at(index: number): string | undefined;
	localeCompare(that: string, locales?: string | string[], options?: any): number;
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
	readonly isConcatSpreadable: unique symbol;
	readonly match: unique symbol;
	readonly matchAll: unique symbol;
	readonly replace: unique symbol;
	readonly search: unique symbol;
	readonly species: unique symbol;
	readonly split: unique symbol;
	readonly toPrimitive: unique symbol;
	readonly toStringTag: unique symbol;
	readonly unscopables: unique symbol;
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
	readonly dotAll: boolean;
	readonly sticky: boolean;
	readonly unicode: boolean;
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
	toString(): string;
}

interface ErrorConstructor {
	new (message?: string, options?: ErrorOptions): Error;
	(message?: string, options?: ErrorOptions): Error;
	readonly prototype: Error;
}
declare var Error: ErrorConstructor;

interface _SubErrorConstructor<T extends Error> extends ErrorConstructor {
	new (message?: string, options?: ErrorOptions): T;
	(message?: string, options?: ErrorOptions): T;
	readonly prototype: T;
}
interface EvalError extends Error {}
declare var EvalError: _SubErrorConstructor<EvalError>;
interface RangeError extends Error {}
declare var RangeError: _SubErrorConstructor<RangeError>;
interface ReferenceError extends Error {}
declare var ReferenceError: _SubErrorConstructor<ReferenceError>;
interface SyntaxError extends Error {}
declare var SyntaxError: _SubErrorConstructor<SyntaxError>;
interface TypeError extends Error {}
declare var TypeError: _SubErrorConstructor<TypeError>;
interface URIError extends Error {}
declare var URIError: _SubErrorConstructor<URIError>;

interface AggregateError extends Error {
	errors: any[];
}
declare var AggregateError: {
	new (errors: Iterable<any>, message?: string, options?: ErrorOptions): AggregateError;
	(errors: Iterable<any>, message?: string, options?: ErrorOptions): AggregateError;
	readonly prototype: AggregateError;
};

// --- Proxy & Reflect ---

interface ProxyHandler<T extends object> {
	apply?(target: T, thisArg: any, argArray: any[]): any;
	construct?(target: T, argArray: any[], newTarget: Function): object;
	defineProperty?(target: T, property: string | symbol, attributes: PropertyDescriptor): boolean;
	deleteProperty?(target: T, p: string | symbol): boolean;
	get?(target: T, p: string | symbol, receiver: any): any;
	getOwnPropertyDescriptor?(target: T, p: string | symbol): PropertyDescriptor | undefined;
	getPrototypeOf?(target: T): object | null;
	has?(target: T, p: string | symbol): boolean;
	isExtensible?(target: T): boolean;
	ownKeys?(target: T): ArrayLike<string | symbol>;
	preventExtensions?(target: T): boolean;
	set?(target: T, p: string | symbol, newValue: any, receiver: any): boolean;
	setPrototypeOf?(target: T, v: object | null): boolean;
}

interface ProxyConstructor {
	revocable<T extends object>(target: T, handler: ProxyHandler<T>): { proxy: T; revoke: () => void };
	new <T extends object>(target: T, handler: ProxyHandler<T>): T;
}
declare var Proxy: ProxyConstructor;

declare namespace Reflect {
	function apply<T, A extends readonly any[], R>(target: (this: T, ...args: A) => R, thisArgument: T, argumentsList: Readonly<A>): R;
	function apply(target: Function | ((...args: any[]) => any), thisArgument: any, argumentsList: ArrayLike<any>): any;
	function construct<A extends readonly any[], R>(target: new (...args: A) => R, argumentsList: Readonly<A>, newTarget?: new (...args: any) => any): R;
	function construct(target: Function | (new (...args: any[]) => any), argumentsList: ArrayLike<any>, newTarget?: Function | (new (...args: any[]) => any)): any;
	function defineProperty(target: object, propertyKey: PropertyKey, attributes: PropertyDescriptor & ThisType<any>): boolean;
	function deleteProperty(target: object, propertyKey: PropertyKey): boolean;
	function get<T extends object, P extends PropertyKey>(target: T, propertyKey: P, receiver?: unknown): P extends keyof T ? T[P] : any;
	function getOwnPropertyDescriptor<T extends object, P extends PropertyKey>(target: T, propertyKey: P): TypedPropertyDescriptor<P extends keyof T ? T[P] : any> | undefined;
	function getPrototypeOf(target: object): object | null;
	function has(target: object, propertyKey: PropertyKey): boolean;
	function isExtensible(target: object): boolean;
	function ownKeys(target: object): (string | symbol)[];
	function preventExtensions(target: object): boolean;
	function set<T extends object, P extends PropertyKey>(target: T, propertyKey: P, value: P extends keyof T ? T[P] : any, receiver?: any): boolean;
	function set(target: object, propertyKey: PropertyKey, value: any, receiver?: any): boolean;
	function setPrototypeOf(target: object, proto: object | null): boolean;
}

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

interface IterableIterator<T> extends Iterator<T>, Iterable<T> {
	[Symbol.iterator](): IterableIterator<T>;
}

interface Generator<T = unknown, TReturn = any, TNext = any> extends Iterator<T, TReturn, TNext>, Iterable<T> {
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

interface AsyncIterableIterator<T> extends AsyncIterator<T>, AsyncIterable<T> {
	[Symbol.asyncIterator](): AsyncIterableIterator<T>;
}

interface AsyncGenerator<T = unknown, TReturn = any, TNext = any> extends AsyncIterator<T, TReturn, TNext>, AsyncIterable<T> {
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

type _ArrCb<T, A, R> = (value: T, index: number, array: A) => R;
type _ArrRed<T, A, R> = (previousValue: R, currentValue: T, currentIndex: number, array: A) => R;
type _ForEachCb<V, K, P> = (value: V, key: K, parent: P) => void;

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
	every(predicate: _ArrCb<T, readonly T[], unknown>, thisArg?: any): boolean;
	some(predicate: _ArrCb<T, readonly T[], unknown>, thisArg?: any): boolean;
	forEach(callbackfn: _ArrCb<T, readonly T[], void>, thisArg?: any): void;
	map<U>(callbackfn: _ArrCb<T, readonly T[], U>, thisArg?: any): U[];
	filter<S extends T>(predicate: (value: T, index: number, array: readonly T[]) => value is S, thisArg?: any): S[];
	filter(predicate: _ArrCb<T, readonly T[], unknown>, thisArg?: any): T[];
	reduce(callbackfn: _ArrRed<T, readonly T[], T>): T;
	reduce(callbackfn: _ArrRed<T, readonly T[], T>, initialValue: T): T;
	reduce<U>(callbackfn: _ArrRed<T, readonly T[], U>, initialValue: U): U;
	reduceRight(callbackfn: _ArrRed<T, readonly T[], T>): T;
	reduceRight(callbackfn: _ArrRed<T, readonly T[], T>, initialValue: T): T;
	reduceRight<U>(callbackfn: _ArrRed<T, readonly T[], U>, initialValue: U): U;
	find<S extends T>(predicate: (value: T, index: number, obj: readonly T[]) => value is S, thisArg?: any): S | undefined;
	find(predicate: _ArrCb<T, readonly T[], unknown>, thisArg?: any): T | undefined;
	findIndex(predicate: _ArrCb<T, readonly T[], unknown>, thisArg?: any): number;
	flat<D extends number = 1>(depth?: D): FlatArray<T, D>[];
	flatMap<U>(callback: _ArrCb<T, readonly T[], U | readonly U[]>, thisArg?: any): U[];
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
	every(predicate: _ArrCb<T, T[], unknown>, thisArg?: any): boolean;
	some(predicate: _ArrCb<T, T[], unknown>, thisArg?: any): boolean;
	forEach(callbackfn: _ArrCb<T, T[], void>, thisArg?: any): void;
	map<U>(callbackfn: _ArrCb<T, T[], U>, thisArg?: any): U[];
	filter<S extends T>(predicate: (value: T, index: number, array: T[]) => value is S, thisArg?: any): S[];
	filter(predicate: _ArrCb<T, T[], unknown>, thisArg?: any): T[];
	reduce(callbackfn: _ArrRed<T, T[], T>): T;
	reduce(callbackfn: _ArrRed<T, T[], T>, initialValue: T): T;
	reduce<U>(callbackfn: _ArrRed<T, T[], U>, initialValue: U): U;
	reduceRight(callbackfn: _ArrRed<T, T[], T>): T;
	reduceRight(callbackfn: _ArrRed<T, T[], T>, initialValue: T): T;
	reduceRight<U>(callbackfn: _ArrRed<T, T[], U>, initialValue: U): U;
	find<S extends T>(predicate: (value: T, index: number, obj: T[]) => value is S, thisArg?: any): S | undefined;
	find(predicate: _ArrCb<T, T[], unknown>, thisArg?: any): T | undefined;
	findIndex(predicate: _ArrCb<T, T[], unknown>, thisArg?: any): number;
	flat<D extends number = 1>(depth?: D): FlatArray<T, D>[];
	flatMap<U>(callback: _ArrCb<T, T[], U | readonly U[]>, thisArg?: any): U[];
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

interface ReadonlyMap<K, V> extends Iterable<[K, V]> {
	forEach(callbackfn: _ForEachCb<V, K, ReadonlyMap<K, V>>, thisArg?: any): void;
	get(key: K): V | undefined;
	has(key: K): boolean;
	readonly size: number;
	entries(): IterableIterator<[K, V]>;
	keys(): IterableIterator<K>;
	values(): IterableIterator<V>;
	[Symbol.iterator](): IterableIterator<[K, V]>;
}

interface Map<K, V> extends Iterable<[K, V]> {
	clear(): void;
	delete(key: K): boolean;
	forEach(callbackfn: _ForEachCb<V, K, Map<K, V>>, thisArg?: any): void;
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

interface ReadonlySet<T> extends Iterable<T> {
	forEach(callbackfn: _ForEachCb<T, T, ReadonlySet<T>>, thisArg?: any): void;
	has(value: T): boolean;
	readonly size: number;
	entries(): IterableIterator<[T, T]>;
	keys(): IterableIterator<T>;
	values(): IterableIterator<T>;
	[Symbol.iterator](): IterableIterator<T>;
}

interface Set<T> extends Iterable<T> {
	add(value: T): this;
	clear(): void;
	delete(value: T): boolean;
	forEach(callbackfn: _ForEachCb<T, T, Set<T>>, thisArg?: any): void;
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

// --- Binary & TypedArray Types (ES2022 / TS 5.7+) ---

interface ArrayBuffer {
	readonly byteLength: number;
	slice(begin?: number, end?: number): ArrayBuffer;
	readonly [Symbol.toStringTag]: "ArrayBuffer";
}
interface ArrayBufferConstructor {
	readonly prototype: ArrayBuffer;
	new (byteLength: number): ArrayBuffer;
	isView(arg: any): arg is ArrayBufferView;
}
declare var ArrayBuffer: ArrayBufferConstructor;

interface SharedArrayBuffer {
	readonly byteLength: number;
	slice(begin?: number, end?: number): SharedArrayBuffer;
	readonly [Symbol.toStringTag]: "SharedArrayBuffer";
}
declare var SharedArrayBuffer: {
	readonly prototype: SharedArrayBuffer;
	new (byteLength?: number): SharedArrayBuffer;
};

type ArrayBufferLike = ArrayBuffer | SharedArrayBuffer;

interface ArrayBufferView<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> {
	readonly buffer: TArrayBuffer;
	readonly byteLength: number;
	readonly byteOffset: number;
}

interface DataView<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends ArrayBufferView<TArrayBuffer> {
	getFloat32(byteOffset: number, littleEndian?: boolean): number;
	getFloat64(byteOffset: number, littleEndian?: boolean): number;
	getInt8(byteOffset: number): number;
	getInt16(byteOffset: number, littleEndian?: boolean): number;
	getInt32(byteOffset: number, littleEndian?: boolean): number;
	getUint8(byteOffset: number): number;
	getUint16(byteOffset: number, littleEndian?: boolean): number;
	getUint32(byteOffset: number, littleEndian?: boolean): number;
	getBigInt64(byteOffset: number, littleEndian?: boolean): bigint;
	getBigUint64(byteOffset: number, littleEndian?: boolean): bigint;
	setFloat32(byteOffset: number, value: number, littleEndian?: boolean): void;
	setFloat64(byteOffset: number, value: number, littleEndian?: boolean): void;
	setInt8(byteOffset: number, value: number): void;
	setInt16(byteOffset: number, value: number, littleEndian?: boolean): void;
	setInt32(byteOffset: number, value: number, littleEndian?: boolean): void;
	setUint8(byteOffset: number, value: number): void;
	setUint16(byteOffset: number, value: number, littleEndian?: boolean): void;
	setUint32(byteOffset: number, value: number, littleEndian?: boolean): void;
	setBigInt64(byteOffset: number, value: bigint, littleEndian?: boolean): void;
	setBigUint64(byteOffset: number, value: bigint, littleEndian?: boolean): void;
}
declare var DataView: {
	readonly prototype: DataView<ArrayBufferLike>;
	new <TArrayBuffer extends ArrayBufferLike = ArrayBuffer>(buffer: TArrayBuffer, byteOffset?: number, byteLength?: number): DataView<TArrayBuffer>;
};

interface _TypedArray<TSelf, TElem, TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends ArrayBufferView<TArrayBuffer>, Iterable<TElem> {
	readonly BYTES_PER_ELEMENT: number;
	readonly length: number;
	[index: number]: TElem;
	at(index: number): TElem | undefined;
	copyWithin(target: number, start: number, end?: number): this;
	every(predicate: _ArrCb<TElem, this, unknown>, thisArg?: any): boolean;
	fill(value: TElem, start?: number, end?: number): this;
	filter(predicate: _ArrCb<TElem, this, any>, thisArg?: any): TSelf;
	find(predicate: _ArrCb<TElem, this, boolean>, thisArg?: any): TElem | undefined;
	findIndex(predicate: _ArrCb<TElem, this, boolean>, thisArg?: any): number;
	forEach(callbackfn: _ArrCb<TElem, this, void>, thisArg?: any): void;
	includes(searchElement: TElem, fromIndex?: number): boolean;
	indexOf(searchElement: TElem, fromIndex?: number): number;
	join(separator?: string): string;
	lastIndexOf(searchElement: TElem, fromIndex?: number): number;
	map(callbackfn: _ArrCb<TElem, this, TElem>, thisArg?: any): TSelf;
	reduce(callbackfn: _ArrRed<TElem, this, TElem>, initialValue?: TElem): TElem;
	reduce<U>(callbackfn: _ArrRed<TElem, this, U>, initialValue: U): U;
	reduceRight(callbackfn: _ArrRed<TElem, this, TElem>, initialValue?: TElem): TElem;
	reduceRight<U>(callbackfn: _ArrRed<TElem, this, U>, initialValue: U): U;
	reverse(): this;
	set(array: ArrayLike<TElem>, offset?: number): void;
	slice(start?: number, end?: number): TSelf;
	subarray(begin?: number, end?: number): this;
	some(predicate: _ArrCb<TElem, this, unknown>, thisArg?: any): boolean;
	sort(compareFn?: (a: TElem, b: TElem) => number | bigint): this;
	toString(): string;
	entries(): IterableIterator<[number, TElem]>;
	keys(): IterableIterator<number>;
	values(): IterableIterator<TElem>;
	[Symbol.iterator](): IterableIterator<TElem>;
}

interface _TypedArrayCtor<TInst, TElem = number> {
	readonly prototype: TInst;
	readonly BYTES_PER_ELEMENT: number;
	new (length?: number): TInst;
	new (array: ArrayLike<TElem> | Iterable<TElem>): TInst;
	new (buffer: ArrayBufferLike, byteOffset?: number, length?: number): TInst;
	of(...items: TElem[]): TInst;
	from(arrayLike: ArrayLike<TElem> | Iterable<TElem>): TInst;
	from<T>(arrayLike: ArrayLike<T> | Iterable<T>, mapfn: (v: T, k: number) => TElem, thisArg?: any): TInst;
}

interface Uint8Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Uint8Array<ArrayBuffer>, number, TArrayBuffer> {}
interface Uint8ArrayConstructor extends _TypedArrayCtor<Uint8Array<ArrayBuffer>> {
	new <TArrayBuffer extends ArrayBufferLike = ArrayBuffer>(buffer: TArrayBuffer, byteOffset?: number, length?: number): Uint8Array<TArrayBuffer>;
}
declare var Uint8Array: Uint8ArrayConstructor;

interface Int8Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Int8Array<ArrayBuffer>, number, TArrayBuffer> {}
declare var Int8Array: _TypedArrayCtor<Int8Array<ArrayBuffer>>;
interface Uint8ClampedArray<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Uint8ClampedArray<ArrayBuffer>, number, TArrayBuffer> {}
declare var Uint8ClampedArray: _TypedArrayCtor<Uint8ClampedArray<ArrayBuffer>>;
interface Int16Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Int16Array<ArrayBuffer>, number, TArrayBuffer> {}
declare var Int16Array: _TypedArrayCtor<Int16Array<ArrayBuffer>>;
interface Uint16Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Uint16Array<ArrayBuffer>, number, TArrayBuffer> {}
declare var Uint16Array: _TypedArrayCtor<Uint16Array<ArrayBuffer>>;
interface Int32Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Int32Array<ArrayBuffer>, number, TArrayBuffer> {}
declare var Int32Array: _TypedArrayCtor<Int32Array<ArrayBuffer>>;
interface Uint32Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Uint32Array<ArrayBuffer>, number, TArrayBuffer> {}
declare var Uint32Array: _TypedArrayCtor<Uint32Array<ArrayBuffer>>;
interface Float32Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Float32Array<ArrayBuffer>, number, TArrayBuffer> {}
declare var Float32Array: _TypedArrayCtor<Float32Array<ArrayBuffer>>;
interface Float64Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Float64Array<ArrayBuffer>, number, TArrayBuffer> {}
declare var Float64Array: _TypedArrayCtor<Float64Array<ArrayBuffer>>;
interface BigInt64Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<BigInt64Array<ArrayBuffer>, bigint, TArrayBuffer> {}
declare var BigInt64Array: _TypedArrayCtor<BigInt64Array<ArrayBuffer>, bigint>;
interface BigUint64Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<BigUint64Array<ArrayBuffer>, bigint, TArrayBuffer> {}
declare var BigUint64Array: _TypedArrayCtor<BigUint64Array<ArrayBuffer>, bigint>;

type BufferSource = ArrayBufferView | ArrayBuffer;

interface TextEncoder {
	readonly encoding: string;
	encode(input?: string): Uint8Array<ArrayBuffer>;
	encodeInto(source: string, destination: Uint8Array<ArrayBufferLike>): { read: number; written: number };
}
declare var TextEncoder: _Ctor<TextEncoder>;

interface TextDecoder {
	readonly encoding: string;
	readonly fatal: boolean;
	readonly ignoreBOM: boolean;
	decode(input?: BufferSource | SharedArrayBuffer, options?: { stream?: boolean }): string;
}
declare var TextDecoder: {
	prototype: TextDecoder;
	new (label?: string, options?: { fatal?: boolean; ignoreBOM?: boolean }): TextDecoder;
};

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
declare function structuredClone<T>(value: T, options?: { transfer?: any[] }): T;

// --- Web Streams, Fetch, Files, URL, Crypto, Performance ---

type _PipeOpts = { preventAbort?: boolean; preventCancel?: boolean; preventClose?: boolean; signal?: AbortSignal };
type _Strat<T = any> = { highWaterMark?: number; size?(chunk: T): number };

interface ReadableStreamDefaultReader<R = any> {
	readonly closed: Promise<undefined>;
	cancel(reason?: any): Promise<void>;
	read(): Promise<{ done: false; value: R } | { done: true; value?: R }>;
	releaseLock(): void;
}
interface ReadableStreamDefaultController<R = any> {
	readonly desiredSize: number | null;
	close(): void;
	enqueue(chunk?: R): void;
	error(e?: any): void;
}
interface ReadableStream<R = any> extends AsyncIterable<R> {
	readonly locked: boolean;
	cancel(reason?: any): Promise<void>;
	getReader(options?: { mode?: "byob" }): ReadableStreamDefaultReader<R>;
	pipeThrough<T>(transform: { readable: ReadableStream<T>; writable: WritableStream<R> }, options?: _PipeOpts): ReadableStream<T>;
	pipeTo(destination: WritableStream<R>, options?: _PipeOpts): Promise<void>;
	tee(): [ReadableStream<R>, ReadableStream<R>];
	values(options?: { preventCancel?: boolean }): AsyncIterableIterator<R>;
	[Symbol.asyncIterator](): AsyncIterableIterator<R>;
}
declare var ReadableStream: {
	prototype: ReadableStream;
	new <R = any>(underlyingSource?: { start?(c: ReadableStreamDefaultController<R>): any; pull?(c: ReadableStreamDefaultController<R>): any; cancel?(r?: any): any; type?: "bytes" }, strategy?: _Strat<R>): ReadableStream<R>;
};

interface WritableStreamDefaultWriter<W = any> {
	readonly closed: Promise<void>;
	readonly desiredSize: number | null;
	readonly ready: Promise<void>;
	abort(reason?: any): Promise<void>;
	close(): Promise<void>;
	releaseLock(): void;
	write(chunk?: W): Promise<void>;
}
interface WritableStream<W = any> {
	readonly locked: boolean;
	abort(reason?: any): Promise<void>;
	close(): Promise<void>;
	getWriter(): WritableStreamDefaultWriter<W>;
}
declare var WritableStream: {
	prototype: WritableStream;
	new <W = any>(underlyingSink?: { abort?(r?: any): any; close?(): any; start?(c: any): any; write?(chunk: W, c: any): any }, strategy?: _Strat<W>): WritableStream<W>;
};

interface TransformStreamDefaultController<O = any> {
	readonly desiredSize: number | null;
	enqueue(chunk?: O): void;
	error(reason?: any): void;
	terminate(): void;
}
interface TransformStream<I = any, O = any> {
	readonly readable: ReadableStream<O>;
	readonly writable: WritableStream<I>;
}
declare var TransformStream: {
	prototype: TransformStream;
	new <I = any, O = any>(transformer?: { flush?(c: TransformStreamDefaultController<O>): any; start?(c: TransformStreamDefaultController<O>): any; transform?(chunk: I, c: TransformStreamDefaultController<O>): any }, ws?: _Strat<I>, rs?: _Strat<O>): TransformStream<I, O>;
};

type HeadersInit = [string, string][] | string[][] | Record<string, string> | Headers;
type BodyInit = ReadableStream | Blob | BufferSource | FormData | URLSearchParams | string;
type ReferrerPolicy = "" | "no-referrer" | "no-referrer-when-downgrade" | "origin" | "origin-when-cross-origin" | "same-origin" | "strict-origin" | "strict-origin-when-cross-origin" | "unsafe-url";
type RequestCache = "default" | "force-cache" | "no-cache" | "no-store" | "only-if-cached" | "reload";
type RequestCredentials = "include" | "omit" | "same-origin";
type RequestMode = "cors" | "navigate" | "no-cors" | "same-origin";
type RequestRedirect = "error" | "follow" | "manual";
type ResponseType = "basic" | "cors" | "default" | "error" | "opaque" | "opaqueredirect";

interface Headers extends Iterable<[string, string]> {
	append(name: string, value: string): void;
	delete(name: string): void;
	get(name: string): string | null;
	getSetCookie(): string[];
	has(name: string): boolean;
	set(name: string, value: string): void;
	forEach(callbackfn: _ForEachCb<string, string, Headers>, thisArg?: any): void;
	entries(): IterableIterator<[string, string]>;
	keys(): IterableIterator<string>;
	values(): IterableIterator<string>;
	[Symbol.iterator](): IterableIterator<[string, string]>;
}
declare var Headers: {
	prototype: Headers;
	new (init?: HeadersInit): Headers;
};

interface Blob {
	readonly size: number;
	readonly type: string;
	arrayBuffer(): Promise<ArrayBuffer>;
	bytes(): Promise<Uint8Array<ArrayBuffer>>;
	slice(start?: number, end?: number, contentType?: string): Blob;
	stream(): ReadableStream<Uint8Array<ArrayBuffer>>;
	text(): Promise<string>;
}
declare var Blob: {
	prototype: Blob;
	new (blobParts?: (BufferSource | Blob | string)[], options?: { endings?: "native" | "transparent"; type?: string }): Blob;
};

interface File extends Blob {
	readonly lastModified: number;
	readonly name: string;
	readonly webkitRelativePath: string;
}
declare var File: {
	prototype: File;
	new (fileBits: (BufferSource | Blob | string)[], fileName: string, options?: { endings?: "native" | "transparent"; type?: string; lastModified?: number }): File;
};

type FormDataEntryValue = File | string;

interface FormData extends Iterable<[string, FormDataEntryValue]> {
	append(name: string, value: string | Blob, fileName?: string): void;
	delete(name: string): void;
	get(name: string): FormDataEntryValue | null;
	getAll(name: string): FormDataEntryValue[];
	has(name: string): boolean;
	set(name: string, value: string | Blob, fileName?: string): void;
	forEach(callbackfn: _ForEachCb<FormDataEntryValue, string, FormData>, thisArg?: any): void;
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
	body?: BodyInit | null;
	cache?: RequestCache;
	credentials?: RequestCredentials;
	headers?: HeadersInit;
	integrity?: string;
	keepalive?: boolean;
	method?: string;
	mode?: RequestMode;
	redirect?: RequestRedirect;
	referrer?: string;
	referrerPolicy?: ReferrerPolicy;
	signal?: AbortSignal | null;
	window?: null;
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
	any(signals: AbortSignal[]): AbortSignal;
	timeout(milliseconds: number): AbortSignal;
};

interface AbortController {
	readonly signal: AbortSignal;
	abort(reason?: any): void;
}
declare var AbortController: _Ctor<AbortController>;

interface Body {
	readonly body: ReadableStream<Uint8Array<ArrayBuffer>> | null;
	readonly bodyUsed: boolean;
	arrayBuffer(): Promise<ArrayBuffer>;
	blob(): Promise<Blob>;
	bytes(): Promise<Uint8Array<ArrayBuffer>>;
	formData(): Promise<FormData>;
	json(): Promise<any>;
	text(): Promise<string>;
}

interface Request extends Body {
	readonly cache: RequestCache;
	readonly credentials: RequestCredentials;
	readonly headers: Headers;
	readonly integrity: string;
	readonly keepalive: boolean;
	readonly method: string;
	readonly mode: RequestMode;
	readonly redirect: RequestRedirect;
	readonly referrer: string;
	readonly referrerPolicy: ReferrerPolicy;
	readonly signal: AbortSignal;
	readonly url: string;
	clone(): Request;
}
declare var Request: {
	prototype: Request;
	new (input: string | URL | Request, init?: RequestInit): Request;
};

interface ResponseInit {
	headers?: HeadersInit;
	status?: number;
	statusText?: string;
}

interface Response extends Body {
	readonly headers: Headers;
	readonly ok: boolean;
	readonly redirected: boolean;
	readonly status: number;
	readonly statusText: string;
	readonly type: ResponseType;
	readonly url: string;
	clone(): Response;
}
declare var Response: {
	prototype: Response;
	new (body?: BodyInit | null, init?: ResponseInit): Response;
	error(): Response;
	json(data: any, init?: ResponseInit): Response;
	redirect(url: string | URL, status?: number): Response;
};

declare function fetch(input: string | URL | Request, init?: RequestInit): Promise<Response>;

interface URLSearchParams extends Iterable<[string, string]> {
	readonly size: number;
	append(name: string, value: string): void;
	delete(name: string, value?: string): void;
	get(name: string): string | null;
	getAll(name: string): string[];
	has(name: string, value?: string): boolean;
	set(name: string, value: string): void;
	sort(): void;
	toString(): string;
	forEach(callbackfn: _ForEachCb<string, string, URLSearchParams>, thisArg?: any): void;
	entries(): IterableIterator<[string, string]>;
	keys(): IterableIterator<string>;
	values(): IterableIterator<string>;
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
	password: string;
	pathname: string;
	port: string;
	protocol: string;
	search: string;
	readonly searchParams: URLSearchParams;
	username: string;
	toString(): string;
	toJSON(): string;
}
declare var URL: {
	prototype: URL;
	new (url: string | URL, base?: string | URL): URL;
	canParse(url: string | URL, base?: string | URL): boolean;
	createObjectURL(obj: Blob): string;
	parse(url: string | URL, base?: string | URL): URL | null;
	revokeObjectURL(url: string): void;
};

type _Alg = string | Record<string, any>;
interface CryptoKey {
	readonly algorithm: Record<string, any>;
	readonly extractable: boolean;
	readonly type: "private" | "public" | "secret";
	readonly usages: string[];
}
interface SubtleCrypto {
	decrypt(algorithm: _Alg, key: CryptoKey, data: BufferSource): Promise<ArrayBuffer>;
	deriveBits(algorithm: _Alg, baseKey: CryptoKey, length?: number | null): Promise<ArrayBuffer>;
	deriveKey(algorithm: _Alg, baseKey: CryptoKey, derivedKeyType: _Alg, extractable: boolean, keyUsages: readonly string[]): Promise<CryptoKey>;
	digest(algorithm: _Alg, data: BufferSource): Promise<ArrayBuffer>;
	encrypt(algorithm: _Alg, key: CryptoKey, data: BufferSource): Promise<ArrayBuffer>;
	exportKey(format: "jwk", key: CryptoKey): Promise<Record<string, any>>;
	exportKey(format: string, key: CryptoKey): Promise<ArrayBuffer>;
	generateKey(algorithm: _Alg, extractable: boolean, keyUsages: readonly string[]): Promise<{ privateKey: CryptoKey; publicKey: CryptoKey } | CryptoKey>;
	importKey(format: "jwk", keyData: Record<string, any>, algorithm: _Alg, extractable: boolean, keyUsages: readonly string[]): Promise<CryptoKey>;
	importKey(format: string, keyData: BufferSource, algorithm: _Alg, extractable: boolean, keyUsages: readonly string[]): Promise<CryptoKey>;
	sign(algorithm: _Alg, key: CryptoKey, data: BufferSource): Promise<ArrayBuffer>;
	unwrapKey(format: string, wrappedKey: BufferSource, unwrappingKey: CryptoKey, unwrapAlgorithm: _Alg, unwrappedKeyAlgorithm: _Alg, extractable: boolean, keyUsages: readonly string[]): Promise<CryptoKey>;
	verify(algorithm: _Alg, key: CryptoKey, signature: BufferSource, data: BufferSource): Promise<boolean>;
	wrapKey(format: string, key: CryptoKey, wrappingKey: CryptoKey, wrapAlgorithm: _Alg): Promise<ArrayBuffer>;
}
interface Crypto {
	readonly subtle: SubtleCrypto;
	getRandomValues<T extends ArrayBufferView>(array: T): T;
	randomUUID(): ` + "`${string}-${string}-${string}-${string}-${string}`" + `;
}
declare var Crypto: _Ctor<Crypto>;
declare var crypto: Crypto;

interface Performance extends EventTarget {
	readonly timeOrigin: number;
	now(): number;
	mark(name: string, options?: any): any;
	measure(name: string, start?: any, end?: string): any;
	clearMarks(name?: string): void;
	clearMeasures(name?: string): void;
	getEntries(): any[];
	getEntriesByName(name: string, type?: string): any[];
	getEntriesByType(type: string): any[];
	toJSON(): any;
}
declare var Performance: _Ctor<Performance>;
declare var performance: Performance;

interface _Ctor<T> { prototype: T; new (): T }
interface _EventCtor<T> { prototype: T; new (type: string, eventInitDict?: EventInit): T }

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
declare var Event: _EventCtor<Event>;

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
declare var UIEvent: _EventCtor<UIEvent>;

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
declare var MouseEvent: _EventCtor<MouseEvent>;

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
declare var PointerEvent: _EventCtor<PointerEvent>;

interface WheelEvent extends MouseEvent {
	readonly deltaMode: number;
	readonly deltaX: number;
	readonly deltaY: number;
	readonly deltaZ: number;
}
declare var WheelEvent: _EventCtor<WheelEvent>;

interface DragEvent extends MouseEvent {
	readonly dataTransfer: any;
}
declare var DragEvent: _EventCtor<DragEvent>;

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
declare var KeyboardEvent: _EventCtor<KeyboardEvent>;

interface FocusEvent extends UIEvent {
	readonly relatedTarget: EventTarget | null;
}
declare var FocusEvent: _EventCtor<FocusEvent>;

interface InputEvent extends UIEvent {
	readonly data: string | null;
	readonly inputType: string;
	readonly isComposing: boolean;
}
declare var InputEvent: _EventCtor<InputEvent>;

interface TouchEvent extends UIEvent {
	readonly altKey: boolean;
	readonly ctrlKey: boolean;
	readonly metaKey: boolean;
	readonly shiftKey: boolean;
}
declare var TouchEvent: _EventCtor<TouchEvent>;

interface ClipboardEvent extends Event {
	readonly clipboardData: any;
}
declare var ClipboardEvent: _EventCtor<ClipboardEvent>;

interface SubmitEvent extends Event {
	readonly submitter: HTMLElement | null;
}
declare var SubmitEvent: _EventCtor<SubmitEvent>;

interface ErrorEvent extends Event {
	readonly colno: number;
	readonly error: any;
	readonly filename: string;
	readonly lineno: number;
	readonly message: string;
}
declare var ErrorEvent: _EventCtor<ErrorEvent>;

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
declare var EventTarget: _Ctor<EventTarget>;

interface NodeList {
	readonly length: number;
	readonly [index: number]: Node;
	item(index: number): Node | null;
	forEach(callbackfn: _ForEachCb<Node, number, NodeList>, thisArg?: any): void;
	[Symbol.iterator](): IterableIterator<Node>;
}

interface NodeListOf<TNode extends Node> extends NodeList {
	readonly length: number;
	readonly [index: number]: TNode;
	item(index: number): TNode;
	forEach(callbackfn: _ForEachCb<TNode, number, NodeListOf<TNode>>, thisArg?: any): void;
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
declare var CSSStyleDeclaration: _Ctor<CSSStyleDeclaration>;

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
declare var Node: _Ctor<Node>;

interface DocumentFragment extends Node {
	querySelector<K extends keyof HTMLElementTagNameMap>(selectors: K): HTMLElementTagNameMap[K] | null;
	querySelector<E extends Element = Element>(selectors: string): E | null;
	querySelectorAll<K extends keyof HTMLElementTagNameMap>(selectors: K): NodeListOf<HTMLElementTagNameMap[K]>;
	querySelectorAll<E extends Element = Element>(selectors: string): NodeListOf<E>;
}
declare var DocumentFragment: _Ctor<DocumentFragment>;

interface ShadowRoot extends DocumentFragment {
	readonly host: Element;
	readonly mode: "open" | "closed";
	innerHTML: string;
}
declare var ShadowRoot: _Ctor<ShadowRoot>;

interface DOMStringMap {
	[name: string]: string | undefined;
}
declare var DOMStringMap: _Ctor<DOMStringMap>;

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
	forEach(callbackfn: _ForEachCb<string, number, DOMTokenList>, thisArg?: any): void;
	[Symbol.iterator](): IterableIterator<string>;
}
declare var DOMTokenList: _Ctor<DOMTokenList>;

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
declare var Element: _Ctor<Element>;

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
declare var HTMLElement: _Ctor<HTMLElement>;

interface HTMLAnchorElement extends HTMLElement {
	download: string;
	href: string;
	rel: string;
	target: string;
}
declare var HTMLAnchorElement: _Ctor<HTMLAnchorElement>;

interface HTMLAreaElement extends HTMLElement {
	alt: string;
	href: string;
	target: string;
}
declare var HTMLAreaElement: _Ctor<HTMLAreaElement>;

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
declare var HTMLMediaElement: _Ctor<HTMLMediaElement>;

interface HTMLAudioElement extends HTMLMediaElement {}
declare var HTMLAudioElement: _Ctor<HTMLAudioElement>;

interface HTMLBodyElement extends HTMLElement {}
declare var HTMLBodyElement: _Ctor<HTMLBodyElement>;

interface HTMLBRElement extends HTMLElement {}
declare var HTMLBRElement: _Ctor<HTMLBRElement>;

interface HTMLButtonElement extends HTMLElement {
	disabled: boolean;
	readonly form: HTMLFormElement | null;
	name: string;
	type: string;
	value: string;
}
declare var HTMLButtonElement: _Ctor<HTMLButtonElement>;

interface HTMLCanvasElement extends HTMLElement {
	height: number;
	width: number;
	getContext(contextId: string, options?: any): any;
	toDataURL(type?: string, quality?: any): string;
}
declare var HTMLCanvasElement: _Ctor<HTMLCanvasElement>;

interface HTMLDetailsElement extends HTMLElement {
	open: boolean;
}
declare var HTMLDetailsElement: _Ctor<HTMLDetailsElement>;

interface HTMLDialogElement extends HTMLElement {
	open: boolean;
	returnValue: string;
	close(returnValue?: string): void;
	show(): void;
	showModal(): void;
}
declare var HTMLDialogElement: _Ctor<HTMLDialogElement>;

interface HTMLDivElement extends HTMLElement {}
declare var HTMLDivElement: _Ctor<HTMLDivElement>;

interface HTMLFieldSetElement extends HTMLElement {
	disabled: boolean;
	name: string;
}
declare var HTMLFieldSetElement: _Ctor<HTMLFieldSetElement>;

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
declare var HTMLFormElement: _Ctor<HTMLFormElement>;

interface HTMLHeadElement extends HTMLElement {}
declare var HTMLHeadElement: _Ctor<HTMLHeadElement>;

interface HTMLHeadingElement extends HTMLElement {}
declare var HTMLHeadingElement: _Ctor<HTMLHeadingElement>;

interface HTMLHRElement extends HTMLElement {}
declare var HTMLHRElement: _Ctor<HTMLHRElement>;

interface HTMLHtmlElement extends HTMLElement {}
declare var HTMLHtmlElement: _Ctor<HTMLHtmlElement>;

interface HTMLIFrameElement extends HTMLElement {
	readonly contentDocument: Document | null;
	readonly contentWindow: Window | null;
	height: string;
	name: string;
	src: string;
	srcdoc: string;
	width: string;
}
declare var HTMLIFrameElement: _Ctor<HTMLIFrameElement>;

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
declare var HTMLImageElement: _Ctor<HTMLImageElement>;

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
declare var HTMLInputElement: _Ctor<HTMLInputElement>;

interface HTMLLabelElement extends HTMLElement {
	readonly control: HTMLElement | null;
	htmlFor: string;
}
declare var HTMLLabelElement: _Ctor<HTMLLabelElement>;

interface HTMLLegendElement extends HTMLElement {}
declare var HTMLLegendElement: _Ctor<HTMLLegendElement>;

interface HTMLLIElement extends HTMLElement {
	value: number;
}
declare var HTMLLIElement: _Ctor<HTMLLIElement>;

interface HTMLLinkElement extends HTMLElement {
	href: string;
	rel: string;
	type: string;
}
declare var HTMLLinkElement: _Ctor<HTMLLinkElement>;

interface HTMLMetaElement extends HTMLElement {
	content: string;
	name: string;
}
declare var HTMLMetaElement: _Ctor<HTMLMetaElement>;

interface HTMLMeterElement extends HTMLElement {
	high: number;
	low: number;
	max: number;
	min: number;
	optimum: number;
	value: number;
}
declare var HTMLMeterElement: _Ctor<HTMLMeterElement>;

interface HTMLOListElement extends HTMLElement {
	reversed: boolean;
	start: number;
}
declare var HTMLOListElement: _Ctor<HTMLOListElement>;

interface HTMLOptionElement extends HTMLElement {
	disabled: boolean;
	readonly index: number;
	label: string;
	selected: boolean;
	text: string;
	value: string;
}
declare var HTMLOptionElement: _Ctor<HTMLOptionElement>;

interface HTMLParagraphElement extends HTMLElement {}
declare var HTMLParagraphElement: _Ctor<HTMLParagraphElement>;

interface HTMLPreElement extends HTMLElement {}
declare var HTMLPreElement: _Ctor<HTMLPreElement>;

interface HTMLProgressElement extends HTMLElement {
	max: number;
	readonly position: number;
	value: number;
}
declare var HTMLProgressElement: _Ctor<HTMLProgressElement>;

interface HTMLQuoteElement extends HTMLElement {
	cite: string;
}
declare var HTMLQuoteElement: _Ctor<HTMLQuoteElement>;

interface HTMLScriptElement extends HTMLElement {
	async: boolean;
	defer: boolean;
	src: string;
	text: string;
	type: string;
}
declare var HTMLScriptElement: _Ctor<HTMLScriptElement>;

interface HTMLSelectElement extends HTMLElement {
	disabled: boolean;
	length: number;
	multiple: boolean;
	name: string;
	required: boolean;
	selectedIndex: number;
	value: string;
}
declare var HTMLSelectElement: _Ctor<HTMLSelectElement>;

interface HTMLSlotElement extends HTMLElement {
	name: string;
	assignedElements(options?: { flatten?: boolean }): Element[];
	assignedNodes(options?: { flatten?: boolean }): Node[];
}
declare var HTMLSlotElement: _Ctor<HTMLSlotElement>;

interface HTMLSpanElement extends HTMLElement {}
declare var HTMLSpanElement: _Ctor<HTMLSpanElement>;

interface HTMLStyleElement extends HTMLElement {
	disabled: boolean;
	media: string;
}
declare var HTMLStyleElement: _Ctor<HTMLStyleElement>;

interface HTMLTableElement extends HTMLElement {}
declare var HTMLTableElement: _Ctor<HTMLTableElement>;

interface HTMLTableRowElement extends HTMLElement {
	readonly rowIndex: number;
	readonly sectionRowIndex: number;
}
declare var HTMLTableRowElement: _Ctor<HTMLTableRowElement>;

interface HTMLTableCellElement extends HTMLElement {
	readonly cellIndex: number;
	colSpan: number;
	rowSpan: number;
}
declare var HTMLTableCellElement: _Ctor<HTMLTableCellElement>;

interface HTMLTableSectionElement extends HTMLElement {}
declare var HTMLTableSectionElement: _Ctor<HTMLTableSectionElement>;

interface HTMLTemplateElement extends HTMLElement {
	readonly content: DocumentFragment;
}
declare var HTMLTemplateElement: _Ctor<HTMLTemplateElement>;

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
declare var HTMLTextAreaElement: _Ctor<HTMLTextAreaElement>;

interface HTMLTitleElement extends HTMLElement {
	text: string;
}
declare var HTMLTitleElement: _Ctor<HTMLTitleElement>;

interface HTMLUListElement extends HTMLElement {}
declare var HTMLUListElement: _Ctor<HTMLUListElement>;

interface HTMLVideoElement extends HTMLMediaElement {
	height: number;
	poster: string;
	readonly videoHeight: number;
	readonly videoWidth: number;
	width: number;
}
declare var HTMLVideoElement: _Ctor<HTMLVideoElement>;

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
declare var Storage: _Ctor<Storage>;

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
declare var Location: _Ctor<Location>;

interface History {
	readonly length: number;
	readonly state: any;
	back(): void;
	forward(): void;
	go(delta?: number): void;
	pushState(data: any, unused: string, url?: string | URL | null): void;
	replaceState(data: any, unused: string, url?: string | URL | null): void;
}
declare var History: _Ctor<History>;

interface Navigator {
	readonly hardwareConcurrency: number;
	readonly language: string;
	readonly languages: readonly string[];
	readonly maxTouchPoints: number;
	readonly onLine: boolean;
	readonly userAgent: string;
}
declare var Navigator: _Ctor<Navigator>;

interface MediaQueryList extends EventTarget {
	readonly matches: boolean;
	readonly media: string;
}
declare var MediaQueryList: _Ctor<MediaQueryList>;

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
declare var Document: _Ctor<Document>;

declare function requestAnimationFrame(callback: (time: number) => void): number;
declare function cancelAnimationFrame(handle: number): void;
declare function matchMedia(query: string): MediaQueryList;

interface Window extends EventTarget {
	readonly document: Document;
	readonly window: Window;
	readonly self: Window;
	readonly console: Console;
	readonly crypto: Crypto;
	readonly performance: Performance;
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
declare var Window: _Ctor<Window>;

declare var document: Document;
declare var window: Window;
declare var location: Location;
declare var history: History;
declare var navigator: Navigator;
declare var localStorage: Storage;
declare var sessionStorage: Storage;
declare var globalThis: typeof globalThis;
`
