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

type _PropKeyPred = (v: PropertyKey) => boolean;
type _ObjBool = (o: any) => boolean;

interface Object {
	constructor: Function;
	toString(): string;
	toLocaleString(): string;
	valueOf(): Object;
	hasOwnProperty: _PropKeyPred;
	isPrototypeOf(v: Object): boolean;
	propertyIsEnumerable: _PropKeyPred;
}

interface ObjectConstructor {
	new (value?: any): Object;
	(): any;
	(value: any): any;
	readonly prototype: Object;
	getPrototypeOf(o: any): any;
	setPrototypeOf(o: any, proto: object | null): any;
	getOwnPropertyDescriptor(o: any, p: PropertyKey): PropertyDescriptor | undefined;
	getOwnPropertyDescriptors<T>(o: T): { [P in keyof T]: TypedPropertyDescriptor<T[P]> } & { [x: string]: PropertyDescriptor };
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
	isSealed: _ObjBool;
	isFrozen: _ObjBool;
	isExtensible: _ObjBool;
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

type _FnVar = (this: Function, thisArg: any, ...argArray: any[]) => any;

interface Function {
	apply(this: Function, thisArg: any, argArray?: any): any;
	call: _FnVar;
	bind: _FnVar;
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
	[Symbol.iterator](): ArrayIterator<any>;
}

type _StrNum = (searchString: string, position?: number) => number;
type _StrBool = (searchString: string, position?: number) => boolean;
type _StrPad = (maxLength: number, fillString?: string) => string;
type _StrLoc = (locales?: string | string[]) => string;
type _StrRep = (searchValue: string | RegExp, replaceValue: string | ((substring: string, ...args: any[]) => string)) => string;

interface String {
	readonly length: number;
	readonly [index: number]: string;
	toString(): string;
	valueOf(): string;
	charAt(pos: number): string;
	charCodeAt(index: number): number;
	codePointAt(pos: number): number | undefined;
	concat(...strings: string[]): string;
	indexOf: _StrNum;
	lastIndexOf: _StrNum;
	includes: _StrBool;
	startsWith: _StrBool;
	endsWith: _StrBool;
	slice(start?: number, end?: number): string;
	substring(start: number, end?: number): string;
	split(splitter: string | RegExp, limit?: number): string[];
	match(matcher: string | RegExp): RegExpMatchArray | null;
	matchAll(regexp: RegExp): RegExpStringIterator<RegExpExecArray>;
	normalize(form?: "NFC" | "NFD" | "NFKC" | "NFKD" | (string & {})): string;
	replace: _StrRep;
	replaceAll: _StrRep;
	search(regexp: string | RegExp): number;
	toLowerCase(): string;
	toUpperCase(): string;
	toLocaleLowerCase: _StrLoc;
	toLocaleUpperCase: _StrLoc;
	trim(): string;
	trimStart(): string;
	trimEnd(): string;
	padStart: _StrPad;
	padEnd: _StrPad;
	repeat(count: number): string;
	at(index: number): string | undefined;
	localeCompare(that: string, locales?: string | string[], options?: any): number;
	[Symbol.iterator](): StringIterator<string>;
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

type _NumFmt = (digits?: number) => string;
type _UnkPred = (number: unknown) => boolean;

interface Number {
	toString(radix?: number): string;
	toFixed: _NumFmt;
	toExponential: _NumFmt;
	toPrecision: _NumFmt;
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
	isFinite: _UnkPred;
	isInteger: _UnkPred;
	isNaN: _UnkPred;
	isSafeInteger: _UnkPred;
	parseFloat: _StrOp<number>;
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

type _DateArgs = [year: number, monthIndex: number, date?: number, hours?: number, minutes?: number, seconds?: number, ms?: number];

interface DateConstructor {
	new (): Date;
	new (value: number | string | Date): Date;
	new (...args: _DateArgs): Date;
	(): string;
	readonly prototype: Date;
	parse: _StrOp<number>;
	UTC(...args: _DateArgs): number;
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
	type _ObjFn<R = boolean> = (target: object) => R;
	type _KeyPred = (target: object, propertyKey: PropertyKey) => boolean;
	function apply<T, A extends readonly any[], R>(target: (this: T, ...args: A) => R, thisArgument: T, argumentsList: Readonly<A>): R;
	function apply(target: Function | ((...args: any[]) => any), thisArgument: any, argumentsList: ArrayLike<any>): any;
	function construct<A extends readonly any[], R>(target: new (...args: A) => R, argumentsList: Readonly<A>, newTarget?: new (...args: any) => any): R;
	function construct(target: Function | (new (...args: any[]) => any), argumentsList: ArrayLike<any>, newTarget?: Function | (new (...args: any[]) => any)): any;
	function defineProperty(target: object, propertyKey: PropertyKey, attributes: PropertyDescriptor & ThisType<any>): boolean;
	const deleteProperty: _KeyPred;
	function get<T extends object, P extends PropertyKey>(target: T, propertyKey: P, receiver?: unknown): P extends keyof T ? T[P] : any;
	function getOwnPropertyDescriptor<T extends object, P extends PropertyKey>(target: T, propertyKey: P): TypedPropertyDescriptor<P extends keyof T ? T[P] : any> | undefined;
	const getPrototypeOf: _ObjFn<object | null>;
	const has: _KeyPred;
	const isExtensible: _ObjFn;
	const ownKeys: _ObjFn<(string | symbol)[]>;
	const preventExtensions: _ObjFn;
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

interface Iterable<T, TReturn = any, TNext = any> {
	[Symbol.iterator](): Iterator<T, TReturn, TNext>;
}

interface IterableIterator<T, TReturn = any, TNext = any> extends Iterator<T, TReturn, TNext>, Iterable<T, TReturn, TNext> {
	[Symbol.iterator](): IterableIterator<T, TReturn, TNext>;
}

interface IteratorObject<T, TReturn = unknown, TNext = unknown> extends Iterator<T, TReturn, TNext>, Iterable<T, TReturn, TNext> {
	[Symbol.iterator](): IteratorObject<T, TReturn, TNext>;
}

type BuiltinIteratorReturn = undefined;

interface ArrayIterator<T> extends IteratorObject<T, BuiltinIteratorReturn, unknown> {
	[Symbol.iterator](): ArrayIterator<T>;
}

interface MapIterator<T> extends IteratorObject<T, BuiltinIteratorReturn, unknown> {
	[Symbol.iterator](): MapIterator<T>;
}

interface SetIterator<T> extends IteratorObject<T, BuiltinIteratorReturn, unknown> {
	[Symbol.iterator](): SetIterator<T>;
}

interface StringIterator<T> extends IteratorObject<T, BuiltinIteratorReturn, unknown> {
	[Symbol.iterator](): StringIterator<T>;
}

interface RegExpStringIterator<T> extends IteratorObject<T, BuiltinIteratorReturn, unknown> {
	[Symbol.iterator](): RegExpStringIterator<T>;
}

interface Generator<T = unknown, TReturn = any, TNext = any> extends IteratorObject<T, TReturn, TNext> {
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

interface AsyncIterable<T, TReturn = any, TNext = any> {
	[Symbol.asyncIterator](): AsyncIterator<T, TReturn, TNext>;
}

interface AsyncIterableIterator<T, TReturn = any, TNext = any> extends AsyncIterator<T, TReturn, TNext>, AsyncIterable<T, TReturn, TNext> {
	[Symbol.asyncIterator](): AsyncIterableIterator<T, TReturn, TNext>;
}

interface AsyncIteratorObject<T, TReturn = unknown, TNext = unknown> extends AsyncIterator<T, TReturn, TNext>, AsyncIterable<T, TReturn, TNext> {
	[Symbol.asyncIterator](): AsyncIteratorObject<T, TReturn, TNext>;
}

interface AsyncGenerator<T = unknown, TReturn = any, TNext = any> extends AsyncIteratorObject<T, TReturn, TNext> {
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
	Depth extends -1 ? Arr :
	Arr extends ReadonlyArray<infer InnerArr> ? FlatArray<InnerArr, [-1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20][Depth]> :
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
	findLast<S extends T>(predicate: (value: T, index: number, array: readonly T[]) => value is S, thisArg?: any): S | undefined;
	findLast(predicate: _ArrCb<T, readonly T[], unknown>, thisArg?: any): T | undefined;
	findLastIndex(predicate: _ArrCb<T, readonly T[], unknown>, thisArg?: any): number;
	flat<D extends number = 1>(depth?: D): FlatArray<readonly T[], D>[];
	flatMap<U>(callback: _ArrCb<T, readonly T[], U | readonly U[]>, thisArg?: any): U[];
	at(index: number): T | undefined;
	toReversed(): T[];
	toSorted(compareFn?: (a: T, b: T) => number): T[];
	toSpliced(start: number, deleteCount?: number): T[];
	toSpliced(start: number, deleteCount: number, ...items: T[]): T[];
	with(index: number, value: T): T[];
	entries(): ArrayIterator<[number, T]>;
	keys(): ArrayIterator<number>;
	values(): ArrayIterator<T>;
	[Symbol.iterator](): ArrayIterator<T>;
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
	findLast<S extends T>(predicate: (value: T, index: number, array: T[]) => value is S, thisArg?: any): S | undefined;
	findLast(predicate: _ArrCb<T, T[], unknown>, thisArg?: any): T | undefined;
	findLastIndex(predicate: _ArrCb<T, T[], unknown>, thisArg?: any): number;
	flat<D extends number = 1>(depth?: D): FlatArray<T[], D>[];
	flatMap<U>(callback: _ArrCb<T, T[], U | readonly U[]>, thisArg?: any): U[];
	fill(value: T, start?: number, end?: number): this;
	at(index: number): T | undefined;
	toReversed(): T[];
	toSorted(compareFn?: (a: T, b: T) => number): T[];
	toSpliced(start: number, deleteCount?: number): T[];
	toSpliced(start: number, deleteCount: number, ...items: T[]): T[];
	with(index: number, value: T): T[];
	entries(): ArrayIterator<[number, T]>;
	keys(): ArrayIterator<number>;
	values(): ArrayIterator<T>;
	[Symbol.iterator](): ArrayIterator<T>;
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

type _PromiseRace = <T>(values: Iterable<T | PromiseLike<T>>) => Promise<Awaited<T>>;

interface PromiseConstructor {
	readonly prototype: Promise<any>;
	new <T>(executor: (resolve: (value: T | PromiseLike<T>) => void, reject: (reason?: any) => void) => void): Promise<T>;
	all<T extends readonly unknown[] | []>(values: T): Promise<{ -readonly [P in keyof T]: Awaited<T[P]> }>;
	all<T>(values: Iterable<T | PromiseLike<T>>): Promise<Awaited<T>[]>;
	allSettled<T extends readonly unknown[] | []>(values: T): Promise<{ -readonly [P in keyof T]: PromiseSettledResult<Awaited<T[P]>> }>;
	allSettled<T>(values: Iterable<T | PromiseLike<T>>): Promise<PromiseSettledResult<Awaited<T>>[]>;
	race: _PromiseRace;
	any: _PromiseRace;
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
	entries(): MapIterator<[K, V]>;
	keys(): MapIterator<K>;
	values(): MapIterator<V>;
	[Symbol.iterator](): MapIterator<[K, V]>;
}

interface Map<K, V> extends ReadonlyMap<K, V> {
	clear(): void;
	delete(key: K): boolean;
	forEach(callbackfn: _ForEachCb<V, K, Map<K, V>>, thisArg?: any): void;
	set(key: K, value: V): this;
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
	entries(): SetIterator<[T, T]>;
	keys(): SetIterator<T>;
	values(): SetIterator<T>;
	[Symbol.iterator](): SetIterator<T>;
}

interface Set<T> extends ReadonlySet<T> {
	add(value: T): this;
	clear(): void;
	delete(value: T): boolean;
	forEach(callbackfn: _ForEachCb<T, T, Set<T>>, thisArg?: any): void;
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

interface WeakRef<T extends WeakKey> {
	readonly [Symbol.toStringTag]: "WeakRef";
	deref(): T | undefined;
}
interface WeakRefConstructor {
	readonly prototype: WeakRef<any>;
	new <T extends WeakKey>(target: T): WeakRef<T>;
}
declare var WeakRef: WeakRefConstructor;

interface FinalizationRegistry<T> {
	readonly [Symbol.toStringTag]: "FinalizationRegistry";
	register(target: WeakKey, heldValue: T, unregisterToken?: WeakKey): void;
	unregister(unregisterToken: WeakKey): boolean;
}
interface FinalizationRegistryConstructor {
	readonly prototype: FinalizationRegistry<any>;
	new <T>(cleanupCallback: (heldValue: T) => void): FinalizationRegistry<T>;
}
declare var FinalizationRegistry: FinalizationRegistryConstructor;

declare namespace Intl {
	type UnicodeBCP47LocaleIdentifier = string;
	type LocalesArgument = UnicodeBCP47LocaleIdentifier | Locale | readonly (UnicodeBCP47LocaleIdentifier | Locale)[] | undefined;
	interface Locale { baseName: string; language: string; region?: string; script?: string; toString(): string }
	const Locale: _Ctor2<Locale, UnicodeBCP47LocaleIdentifier | Locale, Record<string, any>>;
	interface SegmenterOptions { localeMatcher?: "best fit" | "lookup"; granularity?: "grapheme" | "word" | "sentence" }
	interface SegmentData { segment: string; index: number; input: string; isWordLike?: boolean }
	interface Segments { containing(codeUnitIndex?: number): SegmentData | undefined; [Symbol.iterator](): IterableIterator<SegmentData> }
	interface Segmenter { segment(input: string): Segments; resolvedOptions(): { locale: string; granularity: "grapheme" | "word" | "sentence" } }
	const Segmenter: _Ctor2Opt<Segmenter, LocalesArgument, SegmenterOptions> & { supportedLocalesOf(locales: LocalesArgument, options?: SegmenterOptions): string[] };
	function supportedValuesOf(key: "calendar" | "collation" | "currency" | "numberingSystem" | "timeZone" | "unit"): string[];
}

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

interface _Ctor<T> { prototype: T; new (): T }
interface _Ctor1<T, A> { prototype: T; new (a?: A): T }
interface _Ctor1Req<T, A> { prototype: T; new (a: A): T }
interface _Ctor2<T, A, B> { prototype: T; new (a: A, b?: B): T }
interface _Ctor2Opt<T, A, B> { prototype: T; new (a?: A, b?: B): T }

interface SharedArrayBuffer {
	readonly byteLength: number;
	slice(begin?: number, end?: number): SharedArrayBuffer;
	readonly [Symbol.toStringTag]: "SharedArrayBuffer";
}
declare var SharedArrayBuffer: _Ctor1<SharedArrayBuffer, number>;

type ArrayBufferLike = ArrayBuffer | SharedArrayBuffer;

interface ArrayBufferView<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> {
	readonly buffer: TArrayBuffer;
	readonly byteLength: number;
	readonly byteOffset: number;
}

type _DvGet<R = number> = (byteOffset: number, littleEndian?: boolean) => R;
type _DvGet1 = (byteOffset: number) => number;
type _DvSet<V = number> = (byteOffset: number, value: V, littleEndian?: boolean) => void;
type _DvSet1 = (byteOffset: number, value: number) => void;

interface DataView<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends ArrayBufferView<TArrayBuffer> {
	getFloat32: _DvGet;
	getFloat64: _DvGet;
	getInt8: _DvGet1;
	getInt16: _DvGet;
	getInt32: _DvGet;
	getUint8: _DvGet1;
	getUint16: _DvGet;
	getUint32: _DvGet;
	getBigInt64: _DvGet<bigint>;
	getBigUint64: _DvGet<bigint>;
	setFloat32: _DvSet;
	setFloat64: _DvSet;
	setInt8: _DvSet1;
	setInt16: _DvSet;
	setInt32: _DvSet;
	setUint8: _DvSet1;
	setUint16: _DvSet;
	setUint32: _DvSet;
	setBigInt64: _DvSet<bigint>;
	setBigUint64: _DvSet<bigint>;
}
declare var DataView: {
	readonly prototype: DataView<ArrayBufferLike>;
	new <TArrayBuffer extends ArrayBufferLike = ArrayBuffer>(buffer: TArrayBuffer, byteOffset?: number, byteLength?: number): DataView<TArrayBuffer>;
};

type _IdxFn<T, R = number> = (searchElement: T, fromIndex?: number) => R;
type _TypedRed<T, A> = {
	(callbackfn: _ArrRed<T, A, T>, initialValue?: T): T;
	<U>(callbackfn: _ArrRed<T, A, U>, initialValue: U): U;
};

interface _TypedArray<TSelf, TElem, TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends ArrayBufferView<TArrayBuffer>, Iterable<TElem> {
	readonly BYTES_PER_ELEMENT: number;
	readonly length: number;
	[index: number]: TElem;
	at(index: number): TElem | undefined;
	copyWithin(target: number, start: number, end?: number): this;
	every: _CbCall<_ArrCb<TElem, this, unknown>, boolean>;
	fill(value: TElem, start?: number, end?: number): this;
	filter: _CbCall<_ArrCb<TElem, this, any>, TSelf>;
	find: _CbCall<_ArrCb<TElem, this, boolean>, TElem | undefined>;
	findIndex: _CbCall<_ArrCb<TElem, this, boolean>, number>;
	forEach: _CbCall<_ArrCb<TElem, this, void>, void>;
	includes: _IdxFn<TElem, boolean>;
	indexOf: _IdxFn<TElem>;
	join(separator?: string): string;
	lastIndexOf: _IdxFn<TElem>;
	map: _CbCall<_ArrCb<TElem, this, TElem>, TSelf>;
	reduce: _TypedRed<TElem, this>;
	reduceRight: _TypedRed<TElem, this>;
	reverse(): this;
	set(array: ArrayLike<TElem>, offset?: number): void;
	slice(start?: number, end?: number): TSelf;
	subarray(begin?: number, end?: number): this;
	some: _CbCall<_ArrCb<TElem, this, unknown>, boolean>;
	sort(compareFn?: (a: TElem, b: TElem) => number | bigint): this;
	toString(): string;
	entries(): ArrayIterator<[number, TElem]>;
	keys(): ArrayIterator<number>;
	values(): ArrayIterator<TElem>;
	[Symbol.iterator](): ArrayIterator<TElem>;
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

interface Uint8Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Uint8Array<ArrayBuffer>, number, TArrayBuffer> { readonly [Symbol.toStringTag]: "Uint8Array"; }
interface Uint8ArrayConstructor extends _TypedArrayCtor<Uint8Array<ArrayBuffer>> {
	new <TArrayBuffer extends ArrayBufferLike = ArrayBuffer>(buffer: TArrayBuffer, byteOffset?: number, length?: number): Uint8Array<TArrayBuffer>;
}
declare var Uint8Array: Uint8ArrayConstructor;

interface Int8Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Int8Array<ArrayBuffer>, number, TArrayBuffer> { readonly [Symbol.toStringTag]: "Int8Array"; }
declare var Int8Array: _TypedArrayCtor<Int8Array<ArrayBuffer>>;
interface Uint8ClampedArray<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Uint8ClampedArray<ArrayBuffer>, number, TArrayBuffer> { readonly [Symbol.toStringTag]: "Uint8ClampedArray"; }
declare var Uint8ClampedArray: _TypedArrayCtor<Uint8ClampedArray<ArrayBuffer>>;
interface Int16Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Int16Array<ArrayBuffer>, number, TArrayBuffer> { readonly [Symbol.toStringTag]: "Int16Array"; }
declare var Int16Array: _TypedArrayCtor<Int16Array<ArrayBuffer>>;
interface Uint16Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Uint16Array<ArrayBuffer>, number, TArrayBuffer> { readonly [Symbol.toStringTag]: "Uint16Array"; }
declare var Uint16Array: _TypedArrayCtor<Uint16Array<ArrayBuffer>>;
interface Int32Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Int32Array<ArrayBuffer>, number, TArrayBuffer> { readonly [Symbol.toStringTag]: "Int32Array"; }
declare var Int32Array: _TypedArrayCtor<Int32Array<ArrayBuffer>>;
interface Uint32Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Uint32Array<ArrayBuffer>, number, TArrayBuffer> { readonly [Symbol.toStringTag]: "Uint32Array"; }
declare var Uint32Array: _TypedArrayCtor<Uint32Array<ArrayBuffer>>;
interface Float32Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Float32Array<ArrayBuffer>, number, TArrayBuffer> { readonly [Symbol.toStringTag]: "Float32Array"; }
declare var Float32Array: _TypedArrayCtor<Float32Array<ArrayBuffer>>;
interface Float64Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<Float64Array<ArrayBuffer>, number, TArrayBuffer> { readonly [Symbol.toStringTag]: "Float64Array"; }
declare var Float64Array: _TypedArrayCtor<Float64Array<ArrayBuffer>>;
interface BigInt64Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<BigInt64Array<ArrayBuffer>, bigint, TArrayBuffer> { readonly [Symbol.toStringTag]: "BigInt64Array"; }
declare var BigInt64Array: _TypedArrayCtor<BigInt64Array<ArrayBuffer>, bigint>;
interface BigUint64Array<TArrayBuffer extends ArrayBufferLike = ArrayBufferLike> extends _TypedArray<BigUint64Array<ArrayBuffer>, bigint, TArrayBuffer> { readonly [Symbol.toStringTag]: "BigUint64Array"; }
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
declare var TextDecoder: _Ctor2Opt<TextDecoder, string, { fatal?: boolean; ignoreBOM?: boolean }>;

// --- Global Built-ins & Minimal DOM ---

type _Num1 = (x: number) => number;
type _NumVar = (...values: number[]) => number;
type _LogFn = (...data: any[]) => void;
type _StrOp<R = void> = (key: string) => R;
type _StrKV<V = string, R = void> = (key: string, value: V) => R;
type _NumPred = (n: number) => boolean;
type _TimerFn = (handler: (...args: any[]) => void, timeout?: number, ...args: any[]) => number;
type _ClearTimer = (id?: number) => void;

interface Math {
	readonly E: number;
	readonly LN10: number;
	readonly LN2: number;
	readonly PI: number;
	readonly SQRT2: number;
	abs: _Num1;
	ceil: _Num1;
	floor: _Num1;
	max: _NumVar;
	min: _NumVar;
	pow(x: number, y: number): number;
	random(): number;
	round: _Num1;
	sqrt: _Num1;
	trunc: _Num1;
	sign: _Num1;
}
declare var Math: Math;

interface JSON {
	parse(text: string, reviver?: (this: any, key: string, value: any) => any): any;
	stringify(value: any, replacer?: (this: any, key: string, value: any) => any, space?: string | number): string;
	stringify(value: any, replacer?: (number | string)[] | null, space?: string | number): string;
}
declare var JSON: JSON;

interface Console {
	assert(condition?: boolean, ...data: any[]): void;
	clear(): void;
	debug: _LogFn;
	error: _LogFn;
	info: _LogFn;
	log: _LogFn;
	trace: _LogFn;
	warn: _LogFn;
}
declare var console: Console;

declare var eval: _StrOp<any>;
declare function parseInt(string: string, radix?: number): number;
declare var parseFloat: _StrOp<number>;
declare var isNaN: _NumPred;
declare var isFinite: _NumPred;
declare var encodeURI: _StrOp<string>;
declare var decodeURI: _StrOp<string>;
declare function encodeURIComponent(uriComponent: string | number | boolean): string;
declare var decodeURIComponent: _StrOp<string>;
declare var atob: _StrOp<string>;
declare var btoa: _StrOp<string>;
declare var NaN: number;
declare var Infinity: number;
declare var undefined: undefined;

declare var setTimeout: _TimerFn;
declare var clearTimeout: _ClearTimer;
declare var setInterval: _TimerFn;
declare var clearInterval: _ClearTimer;
declare function queueMicrotask(callback: () => void): void;
declare function structuredClone<T>(value: T, options?: { transfer?: any[] }): T;

// --- Web Streams, Fetch, Files, URL, Crypto, Performance ---

type _CbCall<F, R> = (callbackfn: F, thisArg?: any) => R;
type _ReasonFn = (reason?: any) => Promise<void>;
type _AnyFn = (e?: any) => void;
type _SCb<C = any> = (c: C) => any;
type _OptCb = (r?: any) => any;
type _PipeOpts = { preventAbort?: boolean; preventCancel?: boolean; preventClose?: boolean; signal?: AbortSignal };
type _Strat<T = any> = { highWaterMark?: number; size?(chunk: T): number };

interface _IndexList<T> extends Iterable<T> {
	readonly length: number;
	readonly [index: number]: T;
	item(index: number): T | null;
	[Symbol.iterator](): IterableIterator<T>;
}

interface _KVIter<V, P> extends Iterable<[string, V]> {
	forEach: _CbCall<_ForEachCb<V, string, P>, void>;
	entries(): IterableIterator<[string, V]>;
	keys(): IterableIterator<string>;
	values(): IterableIterator<V>;
	[Symbol.iterator](): IterableIterator<[string, V]>;
}

interface ReadableStreamDefaultReader<R = any> {
	readonly closed: Promise<void>;
	cancel: _ReasonFn;
	read(): Promise<{ done: false; value: R } | { done: true; value?: R }>;
	releaseLock(): void;
}
interface ReadableStreamDefaultController<R = any> {
	readonly desiredSize: number | null;
	close(): void;
	enqueue(chunk?: R): void;
	error: _AnyFn;
}
interface ReadableStream<R = any> extends AsyncIterable<R> {
	readonly locked: boolean;
	cancel: _ReasonFn;
	getReader(options?: { mode?: "byob" }): ReadableStreamDefaultReader<R>;
	pipeThrough<T>(transform: { readable: ReadableStream<T>; writable: WritableStream<R> }, options?: _PipeOpts): ReadableStream<T>;
	pipeTo(destination: WritableStream<R>, options?: _PipeOpts): Promise<void>;
	tee(): [ReadableStream<R>, ReadableStream<R>];
	values(options?: { preventCancel?: boolean }): AsyncIterableIterator<R>;
	[Symbol.asyncIterator](): AsyncIterableIterator<R>;
}
declare var ReadableStream: {
	prototype: ReadableStream;
	new <R = any>(underlyingSource?: { start?: _SCb<ReadableStreamDefaultController<R>>; pull?: _SCb<ReadableStreamDefaultController<R>>; cancel?: _OptCb; type?: "bytes" }, strategy?: _Strat<R>): ReadableStream<R>;
};

interface WritableStreamDefaultWriter<W = any> {
	readonly closed: Promise<void>;
	readonly desiredSize: number | null;
	readonly ready: Promise<void>;
	abort: _ReasonFn;
	close(): Promise<void>;
	releaseLock(): void;
	write(chunk?: W): Promise<void>;
}
interface WritableStream<W = any> {
	readonly locked: boolean;
	abort: _ReasonFn;
	close(): Promise<void>;
	getWriter(): WritableStreamDefaultWriter<W>;
}
declare var WritableStream: {
	prototype: WritableStream;
	new <W = any>(underlyingSink?: { abort?: _OptCb; close?(): any; start?: _SCb; write?(chunk: W, c: any): any }, strategy?: _Strat<W>): WritableStream<W>;
};

interface TransformStreamDefaultController<O = any> {
	readonly desiredSize: number | null;
	enqueue(chunk?: O): void;
	error: _AnyFn;
	terminate(): void;
}
interface TransformStream<I = any, O = any> {
	readonly readable: ReadableStream<O>;
	readonly writable: WritableStream<I>;
}
declare var TransformStream: {
	prototype: TransformStream;
	new <I = any, O = any>(transformer?: { flush?: _SCb<TransformStreamDefaultController<O>>; start?: _SCb<TransformStreamDefaultController<O>>; transform?(chunk: I, c: TransformStreamDefaultController<O>): any }, ws?: _Strat<I>, rs?: _Strat<O>): TransformStream<I, O>;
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
	append: _StrKV;
	delete: _StrOp;
	get: _StrOp<string | null>;
	getSetCookie(): string[];
	has: _StrOp<boolean>;
	set: _StrKV;
	forEach: _CbCall<_ForEachCb<string, string, Headers>, void>;
	entries(): IterableIterator<[string, string]>;
	keys(): IterableIterator<string>;
	values(): IterableIterator<string>;
	[Symbol.iterator](): IterableIterator<[string, string]>;
}
declare var Headers: _Ctor1<Headers, HeadersInit>;

interface Blob {
	readonly size: number;
	readonly type: string;
	arrayBuffer(): Promise<ArrayBuffer>;
	bytes(): Promise<Uint8Array<ArrayBuffer>>;
	slice(start?: number, end?: number, contentType?: string): Blob;
	stream(): ReadableStream<Uint8Array<ArrayBuffer>>;
	text(): Promise<string>;
}
type _BlobPart = BufferSource | Blob | string;
type _BlobOpts = { endings?: "native" | "transparent"; type?: string };
declare var Blob: _Ctor2Opt<Blob, _BlobPart[], _BlobOpts>;

interface File extends Blob {
	readonly lastModified: number;
	readonly name: string;
	readonly webkitRelativePath: string;
}
declare var File: {
	prototype: File;
	new (fileBits: _BlobPart[], fileName: string, options?: _BlobOpts & { lastModified?: number }): File;
};

interface FileList extends _IndexList<File> {}
declare var FileList: _Ctor<FileList>;

type FormDataEntryValue = File | string;

interface FormData extends _KVIter<FormDataEntryValue, FormData> {
	append(name: string, value: string | Blob, fileName?: string): void;
	delete: _StrOp;
	get: _StrOp<FormDataEntryValue | null>;
	getAll: _StrOp<FormDataEntryValue[]>;
	has: _StrOp<boolean>;
	set(name: string, value: string | Blob, fileName?: string): void;
}
declare var FormData: _Ctor1<FormData, HTMLElement>;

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
	abort: _AnyFn;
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
type RequestInfo = Request | string;
type _Req = RequestInfo | URL;
declare var Request: _Ctor2<Request, _Req, RequestInit>;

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

declare function fetch(input: _Req, init?: RequestInit): Promise<Response>;

type _CacheQ<R> = (request: _Req, options?: CacheQueryOptions) => Promise<R>;
interface CacheQueryOptions { ignoreMethod?: boolean; ignoreSearch?: boolean; ignoreVary?: boolean }
interface MultiCacheQueryOptions extends CacheQueryOptions { cacheName?: string }
interface Cache {
	add(request: _Req): Promise<void>;
	addAll(requests: Iterable<RequestInfo>): Promise<void>;
	delete: _CacheQ<boolean>;
	keys(request?: _Req, options?: CacheQueryOptions): Promise<readonly Request[]>;
	match: _CacheQ<Response | undefined>;
	matchAll(request?: _Req, options?: CacheQueryOptions): Promise<readonly Response[]>;
	put(request: _Req, response: Response): Promise<void>;
}
declare var Cache: _Ctor<Cache>;
interface CacheStorage {
	delete: _StrOp<Promise<boolean>>;
	has: _StrOp<Promise<boolean>>;
	keys(): Promise<string[]>;
	match(request: _Req, options?: MultiCacheQueryOptions): Promise<Response | undefined>;
	open: _StrOp<Promise<Cache>>;
}
declare var CacheStorage: _Ctor<CacheStorage>;
declare var caches: CacheStorage;

interface URLSearchParams extends _KVIter<string, URLSearchParams> {
	readonly size: number;
	append: _StrKV;
	delete(name: string, value?: string): void;
	get: _StrOp<string | null>;
	getAll: _StrOp<string[]>;
	has(name: string, value?: string): boolean;
	set: _StrKV;
	sort(): void;
	toString(): string;
}
declare var URLSearchParams: _Ctor1<URLSearchParams, string[][] | Record<string, string> | string | URLSearchParams>;

interface _URLBase {
	hash: string;
	host: string;
	hostname: string;
	href: string;
	readonly origin: string;
	pathname: string;
	port: string;
	protocol: string;
	search: string;
	toString(): string;
}

interface URL extends _URLBase {
	password: string;
	readonly searchParams: URLSearchParams;
	username: string;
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

interface Algorithm { name: string }
type KeyAlgorithm = Algorithm;
type AlgorithmIdentifier = Algorithm | string;
type HashAlgorithmIdentifier = AlgorithmIdentifier;
type NamedCurve = string;
type _RawKeyFormat = "pkcs8" | "raw" | "spki";
type KeyFormat = "jwk" | _RawKeyFormat;
type KeyType = "private" | "public" | "secret";
type KeyUsage = "decrypt" | "deriveBits" | "deriveKey" | "encrypt" | "sign" | "unwrapKey" | "verify" | "wrapKey";
interface RsaHashedImportParams extends Algorithm { hash: HashAlgorithmIdentifier }
interface RsaPssParams extends Algorithm { saltLength: number }
interface EcdsaParams extends Algorithm { hash: HashAlgorithmIdentifier }
interface EcKeyImportParams extends Algorithm { namedCurve: NamedCurve }
interface HmacImportParams extends Algorithm { hash: HashAlgorithmIdentifier; length?: number }
interface RsaOtherPrimesInfo { d?: string; r?: string; t?: string }
interface JsonWebKey { alg?: string; crv?: string; d?: string; dp?: string; dq?: string; e?: string; ext?: boolean; k?: string; key_ops?: string[]; kty?: string; n?: string; oth?: RsaOtherPrimesInfo[]; p?: string; q?: string; qi?: string; use?: string; x?: string; y?: string }
interface CryptoKeyPair { privateKey: CryptoKey; publicKey: CryptoKey }

type _Alg = AlgorithmIdentifier | Record<string, any>;
type _Usages = readonly KeyUsage[];
type _CryOp = (algorithm: _Alg, key: CryptoKey, data: BufferSource) => Promise<ArrayBuffer>;
interface CryptoKey {
	readonly algorithm: KeyAlgorithm;
	readonly extractable: boolean;
	readonly type: KeyType;
	readonly usages: KeyUsage[];
}
interface SubtleCrypto {
	decrypt: _CryOp;
	deriveBits(algorithm: _Alg, baseKey: CryptoKey, length?: number | null): Promise<ArrayBuffer>;
	deriveKey(algorithm: _Alg, baseKey: CryptoKey, derivedKeyType: _Alg, extractable: boolean, keyUsages: _Usages): Promise<CryptoKey>;
	digest(algorithm: _Alg, data: BufferSource): Promise<ArrayBuffer>;
	encrypt: _CryOp;
	exportKey(format: "jwk", key: CryptoKey): Promise<JsonWebKey>;
	exportKey(format: _RawKeyFormat, key: CryptoKey): Promise<ArrayBuffer>;
	generateKey(algorithm: _Alg, extractable: boolean, keyUsages: _Usages): Promise<CryptoKeyPair | CryptoKey>;
	importKey(format: "jwk", keyData: JsonWebKey, algorithm: _Alg, extractable: boolean, keyUsages: _Usages): Promise<CryptoKey>;
	importKey(format: _RawKeyFormat, keyData: BufferSource, algorithm: _Alg, extractable: boolean, keyUsages: _Usages): Promise<CryptoKey>;
	sign: _CryOp;
	unwrapKey(format: KeyFormat, wrappedKey: BufferSource, unwrappingKey: CryptoKey, unwrapAlgorithm: _Alg, unwrappedKeyAlgorithm: _Alg, extractable: boolean, keyUsages: _Usages): Promise<CryptoKey>;
	verify(algorithm: _Alg, key: CryptoKey, signature: BufferSource, data: BufferSource): Promise<boolean>;
	wrapKey(format: KeyFormat, key: CryptoKey, wrappingKey: CryptoKey, wrapAlgorithm: _Alg): Promise<ArrayBuffer>;
}
interface Crypto {
	readonly subtle: SubtleCrypto;
	getRandomValues<T extends ArrayBufferView>(array: T): T;
	randomUUID(): ` + "`${string}-${string}-${string}-${string}-${string}`" + `;
}
declare var Crypto: _Ctor<Crypto>;
declare var crypto: Crypto;

type _OptStrFn = (name?: string) => void;
interface Performance extends EventTarget {
	readonly timeOrigin: number;
	now(): number;
	mark(name: string, options?: any): any;
	measure(name: string, start?: any, end?: string): any;
	clearMarks: _OptStrFn;
	clearMeasures: _OptStrFn;
	getEntries(): any[];
	getEntriesByName(name: string, type?: string): any[];
	getEntriesByType(type: string): any[];
	toJSON(): any;
}
declare var Performance: _Ctor<Performance>;
declare var performance: Performance;

interface _EventCtor<T> { prototype: T; new (type: string, eventInitDict?: EventInit): T }
type _EvtFn<T, E> = (this: T, ev: E) => any;
type _AddEvt = boolean | AddEventListenerOptions;
type _RmEvt = boolean | EventListenerOptions;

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
	readonly isTrusted: boolean;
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

interface _ModKeys {
	readonly altKey: boolean;
	readonly ctrlKey: boolean;
	readonly metaKey: boolean;
	readonly shiftKey: boolean;
}

interface MouseEvent extends UIEvent, _ModKeys {
	readonly button: number;
	readonly buttons: number;
	readonly clientX: number;
	readonly clientY: number;
	readonly movementX: number;
	readonly movementY: number;
	readonly offsetX: number;
	readonly offsetY: number;
	readonly pageX: number;
	readonly pageY: number;
	readonly relatedTarget: EventTarget | null;
	readonly screenX: number;
	readonly screenY: number;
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

interface KeyboardEvent extends UIEvent, _ModKeys {
	readonly code: string;
	readonly isComposing: boolean;
	readonly key: string;
	readonly location: number;
	readonly repeat: boolean;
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

interface CompositionEvent extends UIEvent {
	readonly data: string;
}
declare var CompositionEvent: _EventCtor<CompositionEvent>;

interface FormDataEvent extends Event {
	readonly formData: FormData;
}
declare var FormDataEvent: _Ctor2<FormDataEvent, string, EventInit & { formData: FormData }>;

interface CloseEvent extends Event {
	readonly code: number;
	readonly reason: string;
	readonly wasClean: boolean;
}
declare var CloseEvent: _Ctor2<CloseEvent, string, EventInit & { code?: number; reason?: string; wasClean?: boolean }>;

interface TouchEvent extends UIEvent, _ModKeys {}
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
	readonly ports: readonly MessagePort[];
	readonly source: Window | MessagePort | null;
}
declare var MessageEvent: {
	prototype: MessageEvent;
	new <T>(type: string, eventInitDict?: EventInit & { data?: T; origin?: string }): MessageEvent<T>;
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
interface _TimedCssEvent extends Event {
	readonly elapsedTime: number;
	readonly pseudoElement: string;
}
interface TransitionEvent extends _TimedCssEvent {
	readonly propertyName: string;
}
interface AnimationEvent extends _TimedCssEvent {
	readonly animationName: string;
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
	"compositionend": CompositionEvent;
	"compositionstart": CompositionEvent;
	"compositionupdate": CompositionEvent;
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
	"formdata": FormDataEvent;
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

type _EvtListener = EventListener | EventListenerObject;

interface EventListenerOptions {
	capture?: boolean;
}

interface AddEventListenerOptions extends EventListenerOptions {
	once?: boolean;
	passive?: boolean;
	signal?: AbortSignal;
}

interface EventTarget {
	addEventListener(type: string, callback: _EvtListener | null, options?: _AddEvt): void;
	dispatchEvent(event: Event): boolean;
	removeEventListener(type: string, callback: _EvtListener | null, options?: _RmEvt): void;
}
declare var EventTarget: _Ctor<EventTarget>;

interface _TypedEventTarget<TSelf, TMap> extends EventTarget {
	addEventListener<K extends keyof TMap>(type: K, listener: _EvtFn<TSelf, TMap[K]>, options?: _AddEvt): void;
	addEventListener(type: string, listener: _EvtListener, options?: _AddEvt): void;
	removeEventListener<K extends keyof TMap>(type: K, listener: _EvtFn<TSelf, TMap[K]>, options?: _RmEvt): void;
	removeEventListener(type: string, listener: _EvtListener, options?: _RmEvt): void;
}

interface NodeList extends _IndexList<Node>, Iterable<Node> {
	forEach: _CbCall<_ForEachCb<Node, number, NodeList>, void>;
	entries(): IterableIterator<[number, Node]>;
	keys(): IterableIterator<number>;
	values(): IterableIterator<Node>;
	[Symbol.iterator](): IterableIterator<Node>;
}

interface NodeListOf<TNode extends Node> extends Iterable<TNode>, NodeList {
	readonly [index: number]: TNode;
	item(index: number): TNode;
	forEach: _CbCall<_ForEachCb<TNode, number, NodeListOf<TNode>>, void>;
	entries(): IterableIterator<[number, TNode]>;
	keys(): IterableIterator<number>;
	values(): IterableIterator<TNode>;
	[Symbol.iterator](): IterableIterator<TNode>;
}

type _RectInit = { height?: number; width?: number; x?: number; y?: number };
interface _RectCtor<T> {
	prototype: T;
	new (x?: number, y?: number, width?: number, height?: number): T;
	fromRect(other?: _RectInit): T;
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
declare var DOMRectReadOnly: _RectCtor<DOMRectReadOnly>;

interface DOMRect extends DOMRectReadOnly {
	height: number;
	width: number;
	x: number;
	y: number;
}
declare var DOMRect: _RectCtor<DOMRect>;

interface StyleSheet {
	disabled: boolean;
	readonly href: string | null;
	readonly media: any;
	readonly ownerNode: Element | null;
	readonly parentStyleSheet: CSSStyleSheet | null;
	readonly title: string | null;
	readonly type: string;
}
declare var StyleSheet: _Ctor<StyleSheet>;

interface CSSRule {
	cssText: string;
	readonly parentRule: CSSRule | null;
	readonly parentStyleSheet: CSSStyleSheet | null;
	readonly type: number;
}
declare var CSSRule: _Ctor<CSSRule>;

interface CSSRuleList extends _IndexList<CSSRule> {}
declare var CSSRuleList: _Ctor<CSSRuleList>;

interface CSSStyleSheet extends StyleSheet {
	readonly cssRules: CSSRuleList;
	readonly ownerRule: CSSRule | null;
	readonly rules: CSSRuleList;
	deleteRule(index: number): void;
	insertRule(rule: string, index?: number): number;
	replace(text: string): Promise<CSSStyleSheet>;
	replaceSync(text: string): void;
}
declare var CSSStyleSheet: _Ctor1<CSSStyleSheet, { baseURL?: string; disabled?: boolean; media?: string }>;

interface CSSStyleDeclaration {
	cssText: string;
	readonly length: number;
	getPropertyValue: _StrOp<string>;
	removeProperty: _StrOp<string>;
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

type _NodeOrStr = Node | string;
type _NodesFn = (...nodes: _NodeOrStr[]) => void;
type _DataRange<R = void> = (offset: number, count: number) => R;

interface Node extends EventTarget {
	readonly childNodes: NodeList;
	readonly firstChild: Node | null;
	readonly lastChild: Node | null;
	readonly nextSibling: Node | null;
	readonly nodeName: string;
	readonly nodeType: number;
	nodeValue: string | null;
	readonly ownerDocument: Document | null;
	readonly parentElement: HTMLElement | null;
	readonly parentNode: Node | null;
	readonly previousSibling: Node | null;
	textContent: string | null;
	appendChild<T extends Node>(node: T): T;
	cloneNode(deep?: boolean): Node;
	contains(other: Node | null): boolean;
	hasChildNodes(): boolean;
	insertBefore<T extends Node>(node: T, child: Node | null): T;
	removeChild<T extends Node>(child: T): T;
	replaceChild<T extends Node>(node: Node, child: T): T;
}
declare var Node: _Ctor<Node>;

interface ChildNode extends Node {
	after: _NodesFn;
	before: _NodesFn;
	remove(): void;
	replaceWith: _NodesFn;
}

interface HTMLCollection extends _IndexList<Element> {
	namedItem: _StrOp<Element | null>;
}
declare var HTMLCollection: _Ctor<HTMLCollection>;
interface HTMLCollectionOf<T extends Element> extends _IndexList<T> {
	namedItem: _StrOp<T | null>;
}

interface ParentNode extends Node {
	readonly childElementCount: number;
	readonly children: HTMLCollection;
	readonly firstElementChild: Element | null;
	readonly lastElementChild: Element | null;
	append: _NodesFn;
	prepend: _NodesFn;
	replaceChildren: _NodesFn;
	querySelector<K extends keyof HTMLElementTagNameMap>(selectors: K): HTMLElementTagNameMap[K] | null;
	querySelector<E extends Element = Element>(selectors: string): E | null;
	querySelectorAll<K extends keyof HTMLElementTagNameMap>(selectors: K): NodeListOf<HTMLElementTagNameMap[K]>;
	querySelectorAll<E extends Element = Element>(selectors: string): NodeListOf<E>;
}

interface CharacterData extends Node, ChildNode {
	data: string;
	readonly length: number;
	appendData: _StrOp;
	deleteData: _DataRange;
	insertData(offset: number, data: string): void;
	replaceData(offset: number, count: number, data: string): void;
	substringData: _DataRange<string>;
}
declare var CharacterData: _Ctor<CharacterData>;

interface Text extends CharacterData {
	readonly wholeText: string;
	splitText(offset: number): Text;
}
declare var Text: _Ctor1<Text, string>;

interface Comment extends CharacterData {}
declare var Comment: _Ctor1<Comment, string>;

interface Attr extends Node {
	readonly localName: string;
	readonly name: string;
	readonly namespaceURI: string | null;
	readonly ownerElement: Element | null;
	readonly prefix: string | null;
	readonly specified: boolean;
	value: string;
}
declare var Attr: _Ctor<Attr>;

interface NamedNodeMap extends _IndexList<Attr> {
	getNamedItem: _StrOp<Attr | null>;
	removeNamedItem: _StrOp<Attr>;
	setNamedItem(attr: Attr): Attr | null;
}
declare var NamedNodeMap: _Ctor<NamedNodeMap>;

interface DocumentFragment extends Node, ParentNode {}
declare var DocumentFragment: _Ctor<DocumentFragment>;

interface ShadowRoot extends DocumentFragment {
	adoptedStyleSheets: CSSStyleSheet[];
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
	contains: _StrOp<boolean>;
	item(index: number): string | null;
	remove(...tokens: string[]): void;
	replace: _StrKV<string, boolean>;
	toggle(token: string, force?: boolean): boolean;
	forEach: _CbCall<_ForEachCb<string, number, DOMTokenList>, void>;
	[Symbol.iterator](): IterableIterator<string>;
}
declare var DOMTokenList: _Ctor<DOMTokenList>;

interface Element extends Node, ChildNode, ParentNode {
	readonly attributes: NamedNodeMap;
	id: string;
	className: string;
	readonly classList: DOMTokenList;
	innerHTML: string;
	outerHTML: string;
	readonly localName: string;
	readonly shadowRoot: ShadowRoot | null;
	readonly tagName: string;
	readonly nextElementSibling: Element | null;
	readonly previousElementSibling: Element | null;
	attachShadow(init: { mode: "open" | "closed" }): ShadowRoot;
	getAttribute: _StrOp<string | null>;
	setAttribute: _StrKV;
	removeAttribute: _StrOp;
	hasAttribute: _StrOp<boolean>;
	toggleAttribute(qualifiedName: string, force?: boolean): boolean;
	matches: _StrOp<boolean>;
	closest<K extends keyof HTMLElementTagNameMap>(selector: K): HTMLElementTagNameMap[K] | null;
	closest<E extends Element = Element>(selectors: string): E | null;
	getBoundingClientRect(): DOMRect;
	addEventListener<K extends keyof ElementEventMap>(type: K, listener: _EvtFn<Element, ElementEventMap[K]>, options?: _AddEvt): void;
	addEventListener(type: string, listener: _EvtListener, options?: _AddEvt): void;
	removeEventListener<K extends keyof ElementEventMap>(type: K, listener: _EvtFn<Element, ElementEventMap[K]>, options?: _RmEvt): void;
	removeEventListener(type: string, listener: _EvtListener, options?: _RmEvt): void;
}
declare var Element: _Ctor<Element>;

interface _StylableElement extends Element {
	readonly dataset: DOMStringMap;
	readonly style: CSSStyleDeclaration;
	tabIndex: number;
	blur(): void;
	focus(): void;
}
interface SVGElement extends _StylableElement {}
declare var SVGElement: _Ctor<SVGElement>;
interface MathMLElement extends _StylableElement {}
declare var MathMLElement: _Ctor<MathMLElement>;

interface HTMLElement extends _StylableElement {
	dir: string;
	hidden: boolean;
	innerText: string;
	lang: string;
	title: string;
	click(): void;
	addEventListener<K extends keyof HTMLElementEventMap>(type: K, listener: _EvtFn<HTMLElement, HTMLElementEventMap[K]>, options?: _AddEvt): void;
	removeEventListener<K extends keyof HTMLElementEventMap>(type: K, listener: _EvtFn<HTMLElement, HTMLElementEventMap[K]>, options?: _RmEvt): void;
}
declare var HTMLElement: _Ctor<HTMLElement>;

interface _LinkEl extends HTMLElement {
	href: string;
	target: string;
}
interface HTMLAnchorElement extends _LinkEl {
	download: string;
	rel: string;
}
declare var HTMLAnchorElement: _Ctor<HTMLAnchorElement>;

interface HTMLAreaElement extends _LinkEl {
	alt: string;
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

interface _FormCtrl extends HTMLElement {
	disabled: boolean;
	name: string;
	value: string;
}

interface HTMLButtonElement extends _FormCtrl {
	readonly form: HTMLFormElement | null;
	type: string;
}
declare var HTMLButtonElement: _Ctor<HTMLButtonElement>;

interface _SizedEl extends HTMLElement {
	height: number;
	width: number;
}

interface HTMLCanvasElement extends _SizedEl {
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

interface _Validatable {
	checkValidity(): boolean;
	reportValidity(): boolean;
}

interface HTMLFormElement extends HTMLElement, _Validatable {
	action: string;
	readonly elements: any;
	method: string;
	name: string;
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

interface HTMLImageElement extends _SizedEl {
	alt: string;
	readonly complete: boolean;
	loading: string;
	readonly naturalHeight: number;
	readonly naturalWidth: number;
	src: string;
}
declare var HTMLImageElement: _Ctor<HTMLImageElement>;

interface _TextCtrl extends _FormCtrl {
	placeholder: string;
	readOnly: boolean;
	required: boolean;
	select(): void;
}

interface HTMLInputElement extends _TextCtrl, _Validatable {
	checked: boolean;
	files: FileList | null;
	readonly form: HTMLFormElement | null;
	max: string;
	min: string;
	multiple: boolean;
	step: string;
	type: string;
	valueAsNumber: number;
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
	readonly sheet: CSSStyleSheet | null;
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

interface HTMLSelectElement extends _FormCtrl {
	length: number;
	multiple: boolean;
	required: boolean;
	selectedIndex: number;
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
	readonly sheet: CSSStyleSheet | null;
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

interface HTMLTextAreaElement extends _TextCtrl {
	cols: number;
	rows: number;
}
declare var HTMLTextAreaElement: _Ctor<HTMLTextAreaElement>;

interface HTMLTitleElement extends HTMLElement {
	text: string;
}
declare var HTMLTitleElement: _Ctor<HTMLTitleElement>;

interface HTMLUListElement extends HTMLElement {}
declare var HTMLUListElement: _Ctor<HTMLUListElement>;

interface HTMLVideoElement extends HTMLMediaElement, _SizedEl {
	poster: string;
	readonly videoHeight: number;
	readonly videoWidth: number;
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
	getItem: _StrOp<string | null>;
	key(index: number): string | null;
	removeItem: _StrOp;
	setItem: _StrKV;
	[name: string]: any;
}
declare var Storage: _Ctor<Storage>;

type _UrlFn = (url: string | URL) => void;
interface Location extends _URLBase {
	assign: _UrlFn;
	reload(): void;
	replace: _UrlFn;
}
declare var Location: _Ctor<Location>;

type _HistFn = (data: any, unused: string, url?: string | URL | null) => void;
interface History {
	readonly length: number;
	readonly state: any;
	back(): void;
	forward(): void;
	go(delta?: number): void;
	pushState: _HistFn;
	replaceState: _HistFn;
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

type _ObsCb<E, O> = (entries: E[], observer: O) => void;
interface MutationObserverInit { attributeFilter?: string[]; attributeOldValue?: boolean; attributes?: boolean; characterData?: boolean; characterDataOldValue?: boolean; childList?: boolean; subtree?: boolean }
interface MutationRecord {
	readonly addedNodes: NodeList;
	readonly attributeName: string | null;
	readonly attributeNamespace: string | null;
	readonly nextSibling: Node | null;
	readonly oldValue: string | null;
	readonly previousSibling: Node | null;
	readonly removedNodes: NodeList;
	readonly target: Node;
	readonly type: "attributes" | "characterData" | "childList";
}
type MutationCallback = _ObsCb<MutationRecord, MutationObserver>;
interface MutationObserver { disconnect(): void; observe(target: Node, options?: MutationObserverInit): void; takeRecords(): MutationRecord[] }
declare var MutationObserver: _Ctor1Req<MutationObserver, MutationCallback>;

interface ResizeObserverSize { readonly blockSize: number; readonly inlineSize: number }
interface ResizeObserverOptions { box?: "border-box" | "content-box" | "device-pixel-content-box" }
interface ResizeObserverEntry {
	readonly borderBoxSize: readonly ResizeObserverSize[];
	readonly contentBoxSize: readonly ResizeObserverSize[];
	readonly contentRect: DOMRectReadOnly;
	readonly devicePixelContentBoxSize: readonly ResizeObserverSize[];
	readonly target: Element;
}
type ResizeObserverCallback = _ObsCb<ResizeObserverEntry, ResizeObserver>;
interface _ElemObs { disconnect(): void; unobserve(target: Element): void }
interface ResizeObserver extends _ElemObs { observe(target: Element, options?: ResizeObserverOptions): void }
declare var ResizeObserver: _Ctor1Req<ResizeObserver, ResizeObserverCallback>;

interface IntersectionObserverInit { root?: Element | Document | null; rootMargin?: string; scrollMargin?: string; threshold?: number | number[] }
interface IntersectionObserverEntry {
	readonly boundingClientRect: DOMRectReadOnly;
	readonly intersectionRatio: number;
	readonly intersectionRect: DOMRectReadOnly;
	readonly isIntersecting: boolean;
	readonly rootBounds: DOMRectReadOnly | null;
	readonly target: Element;
	readonly time: number;
}
type IntersectionObserverCallback = _ObsCb<IntersectionObserverEntry, IntersectionObserver>;
interface IntersectionObserver extends _ElemObs {
	readonly root: Element | Document | null;
	readonly rootMargin: string;
	readonly scrollMargin: string;
	readonly thresholds: readonly number[];
	observe(target: Element): void;
	takeRecords(): IntersectionObserverEntry[];
}
declare var IntersectionObserver: _Ctor2<IntersectionObserver, IntersectionObserverCallback, IntersectionObserverInit>;

type BinaryType = "arraybuffer" | "blob";
interface _ESConst { readonly CONNECTING: 0; readonly OPEN: 1; readonly CLOSED: 2 }
interface _WSConst { readonly CONNECTING: 0; readonly OPEN: 1; readonly CLOSING: 2; readonly CLOSED: 3 }
interface _NetStream<T, M> extends _TypedEventTarget<T, M> {
	onerror: _EvtFn<T, Event> | null;
	onmessage: _EvtFn<T, MessageEvent> | null;
	onopen: _EvtFn<T, Event> | null;
	readonly readyState: number;
	readonly url: string;
	close(): void;
}

interface WebSocketEventMap { "close": CloseEvent; "error": Event; "message": MessageEvent; "open": Event }
interface WebSocket extends _NetStream<WebSocket, WebSocketEventMap>, _WSConst {
	binaryType: BinaryType;
	readonly bufferedAmount: number;
	readonly extensions: string;
	onclose: _EvtFn<WebSocket, CloseEvent> | null;
	readonly protocol: string;
	close(code?: number, reason?: string): void;
	send(data: _BlobPart): void;
}
declare var WebSocket: _Ctor2<WebSocket, string | URL, string | string[]> & _WSConst;

interface EventSourceInit { withCredentials?: boolean }
interface EventSourceEventMap { "error": Event; "message": MessageEvent; "open": Event }
interface EventSource extends _NetStream<EventSource, EventSourceEventMap>, _ESConst {
	readonly withCredentials: boolean;
}
declare var EventSource: _Ctor2<EventSource, string | URL, EventSourceInit> & _ESConst;

interface MessageEventMap { "message": MessageEvent; "messageerror": MessageEvent }
interface _MsgTarget<T> extends _TypedEventTarget<T, MessageEventMap> {
	onmessage: _EvtFn<T, MessageEvent> | null;
	onmessageerror: _EvtFn<T, MessageEvent> | null;
	close(): void;
}
interface BroadcastChannel extends _MsgTarget<BroadcastChannel> {
	readonly name: string;
	postMessage(message: any): void;
}
declare var BroadcastChannel: _Ctor1Req<BroadcastChannel, string>;

interface MessagePort extends _MsgTarget<MessagePort> {
	postMessage(message: any, transfer?: any[] | { transfer?: any[] }): void;
	start(): void;
}
declare var MessagePort: _Ctor<MessagePort>;

interface MessageChannel { readonly port1: MessagePort; readonly port2: MessagePort }
declare var MessageChannel: _Ctor<MessageChannel>;

interface Document extends Node, ParentNode {
	readonly activeElement: Element | null;
	adoptedStyleSheets: CSSStyleSheet[];
	readonly body: HTMLElement;
	cookie: string;
	readonly documentElement: HTMLElement;
	readonly head: HTMLElement;
	get location(): Location;
	set location(href: string);
	readonly readyState: "loading" | "interactive" | "complete";
	readonly visibilityState: "hidden" | "visible";
	title: string;
	createComment: _StrOp<Comment>;
	createDocumentFragment(): DocumentFragment;
	createElement<K extends keyof HTMLElementTagNameMap>(tagName: K): HTMLElementTagNameMap[K];
	createElement(tagName: string): HTMLElement;
	createElementNS(namespaceURI: string | null, qualifiedName: string): Element;
	createTextNode: _StrOp<Text>;
	getElementById: _StrOp<HTMLElement | null>;
	addEventListener<K extends keyof DocumentEventMap>(type: K, listener: _EvtFn<Document, DocumentEventMap[K]>, options?: _AddEvt): void;
	addEventListener(type: string, listener: _EvtListener, options?: _AddEvt): void;
	removeEventListener<K extends keyof DocumentEventMap>(type: K, listener: _EvtFn<Document, DocumentEventMap[K]>, options?: _RmEvt): void;
	removeEventListener(type: string, listener: _EvtListener, options?: _RmEvt): void;
}
declare var Document: _Ctor<Document>;

declare function requestAnimationFrame(callback: (time: number) => void): number;
declare function cancelAnimationFrame(handle: number): void;
declare function matchMedia(query: string): MediaQueryList;

interface WindowOrWorkerGlobalScope {
	readonly caches: CacheStorage;
	readonly crossOriginIsolated: boolean;
	readonly crypto: Crypto;
	readonly isSecureContext: boolean;
	readonly origin: string;
	readonly performance: Performance;
	atob: typeof atob;
	btoa: typeof btoa;
	clearInterval: typeof clearInterval;
	clearTimeout: typeof clearTimeout;
	fetch: typeof fetch;
	queueMicrotask: typeof queueMicrotask;
	reportError: _AnyFn;
	setInterval: typeof setInterval;
	setTimeout: typeof setTimeout;
	structuredClone: typeof structuredClone;
}

interface Window extends WindowOrWorkerGlobalScope, _TypedEventTarget<Window, WindowEventMap> {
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
	requestAnimationFrame: typeof requestAnimationFrame;
	cancelAnimationFrame: typeof cancelAnimationFrame;
	matchMedia: typeof matchMedia;
}
declare var Window: _Ctor<Window>;

declare var document: Document;
declare var window: Window;
declare var self: Window & typeof globalThis;
declare var location: Location;
declare var history: History;
declare var navigator: Navigator;
declare var localStorage: Storage;
declare var sessionStorage: Storage;
declare var globalThis: typeof globalThis;

interface ImportMeta {
	url: string;
	resolve(specifier: string): string;
}
`
