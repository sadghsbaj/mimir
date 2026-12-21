#+vet explicit-allocators
package svelte_check

// Virtual path for Mimir's embedded Svelte 5 ambient declaration prelude.
SVELTE5_PRELUDE_PATH :: "<mimir-svelte-prelude>/svelte5.d.ts"

// Compact, high-signal Svelte 5 ambient `.d.ts` prelude:
// - Svelte 5 runes (`$state`, `$derived`, `$effect`, `$props`, `$bindable`, `$inspect`, `$host`)
// - Synthetic `svelte2ts` lowering helpers (`__mimir_svelte_*`, `__MimirSvelte*`)
// - Strongly-typed HTML/DOM elements, attributes, and event handlers
// - Ambient module declarations for `svelte`, `svelte/store`, `svelte/reactivity`,
//   `svelte/elements`, `svelte/transition`, `svelte/animate`, `svelte/motion`, `svelte/attachments`
SVELTE5_PRELUDE_DTS :: `
// =============================================================================
// Minimal Compatible DOM Interfaces (merge cleanly with lib.dom.d.ts & built-in prelude)
// =============================================================================

interface UIEvent extends Event {
	readonly detail: number;
}

interface MouseEvent extends UIEvent {
	readonly altKey: boolean;
	readonly button: number;
	readonly buttons: number;
	readonly clientX: number;
	readonly clientY: number;
	readonly ctrlKey: boolean;
	readonly metaKey: boolean;
	readonly shiftKey: boolean;
}

interface PointerEvent extends MouseEvent {
	readonly pointerId: number;
	readonly pointerType: string;
	readonly isPrimary: boolean;
}

interface KeyboardEvent extends UIEvent {
	readonly altKey: boolean;
	readonly code: string;
	readonly ctrlKey: boolean;
	readonly key: string;
	readonly metaKey: boolean;
	readonly repeat: boolean;
	readonly shiftKey: boolean;
}

interface FocusEvent extends UIEvent {
	readonly relatedTarget: EventTarget | null;
}

interface InputEvent extends UIEvent {
	readonly data: string | null;
	readonly inputType: string;
	readonly isComposing: boolean;
}

interface SubmitEvent extends Event {
	readonly submitter: HTMLElement | null;
}

interface WheelEvent extends MouseEvent {
	readonly deltaX: number;
	readonly deltaY: number;
	readonly deltaZ: number;
	readonly deltaMode: number;
}

interface TouchEvent extends UIEvent {
	readonly altKey: boolean;
	readonly ctrlKey: boolean;
	readonly metaKey: boolean;
	readonly shiftKey: boolean;
}

interface DragEvent extends MouseEvent {}
interface ClipboardEvent extends Event {}

interface AnimationEvent extends Event {
	readonly animationName: string;
	readonly elapsedTime: number;
}

interface TransitionEvent extends Event {
	readonly propertyName: string;
	readonly elapsedTime: number;
}

interface FileList {
	readonly length: number;
}

interface SVGElement extends Element {}

interface HTMLInputElement extends HTMLElement {
	value: string;
	checked: boolean;
	disabled: boolean;
	type: string;
	name: string;
	placeholder: string;
	readOnly: boolean;
	required: boolean;
	multiple: boolean;
	indeterminate: boolean;
	files: FileList | null;
	select(): void;
	setSelectionRange(start: number | null, end: number | null, direction?: "forward" | "backward" | "none"): void;
	checkValidity(): boolean;
	reportValidity(): boolean;
}

interface HTMLTextAreaElement extends HTMLElement {
	value: string;
	disabled: boolean;
	name: string;
	placeholder: string;
	readOnly: boolean;
	required: boolean;
	rows: number;
	cols: number;
	select(): void;
	setSelectionRange(start: number | null, end: number | null, direction?: "forward" | "backward" | "none"): void;
	checkValidity(): boolean;
	reportValidity(): boolean;
}

interface HTMLSelectElement extends HTMLElement {
	value: string;
	disabled: boolean;
	name: string;
	required: boolean;
	multiple: boolean;
	selectedIndex: number;
}

interface HTMLOptionElement extends HTMLElement {
	value: string;
	disabled: boolean;
	selected: boolean;
	label: string;
	text: string;
}

interface HTMLButtonElement extends HTMLElement {
	disabled: boolean;
	name: string;
	value: string;
}

interface HTMLAnchorElement extends HTMLElement {
	href: string;
	target: string;
	rel: string;
	download: string;
}

interface HTMLImageElement extends HTMLElement {
	src: string;
	alt: string;
	width: number;
	height: number;
}

interface HTMLFormElement extends HTMLElement {
	action: string;
	method: string;
	name: string;
	noValidate: boolean;
	reset(): void;
	submit(): void;
}

interface HTMLLabelElement extends HTMLElement {
	htmlFor: string;
}

interface HTMLDialogElement extends HTMLElement {
	open: boolean;
	returnValue: string;
	show(): void;
	showModal(): void;
	close(returnValue?: string): void;
}

interface HTMLCanvasElement extends HTMLElement {
	width: number;
	height: number;
}

interface HTMLMediaElement extends HTMLElement {
	src: string;
	currentTime: number;
	readonly duration: number;
	paused: boolean;
	muted: boolean;
	volume: number;
	loop: boolean;
	autoplay: boolean;
	controls: boolean;
	playbackRate: number;
	play(): Promise<void>;
	pause(): void;
}

interface HTMLVideoElement extends HTMLMediaElement {
	width: number;
	height: number;
	poster: string;
}

interface HTMLAudioElement extends HTMLMediaElement {}
interface HTMLDivElement extends HTMLElement {}
interface HTMLSpanElement extends HTMLElement {}
interface HTMLParagraphElement extends HTMLElement {}
interface HTMLHeadingElement extends HTMLElement {}
interface HTMLUListElement extends HTMLElement {}
interface HTMLOListElement extends HTMLElement {}
interface HTMLLIElement extends HTMLElement {}
interface HTMLTableElement extends HTMLElement {}
interface HTMLTableSectionElement extends HTMLElement {}
interface HTMLTableRowElement extends HTMLElement {}
interface HTMLTableCellElement extends HTMLElement {}
interface HTMLIFrameElement extends HTMLElement {
	src: string;
	name: string;
}

// =============================================================================
// Svelte 5 Ambient Runes
// =============================================================================

declare function $state<T>(initial: T): T;
declare function $state<T>(): T | undefined;
declare namespace $state {
	export function raw<T>(initial: T): T;
	export function raw<T>(): T | undefined;
	export function snapshot<T>(state: T): T;
	export function eager<T>(value: T): T;
}

declare function $derived<T>(expression: T): T;
declare namespace $derived {
	export function by<T>(fn: () => T): T;
}

declare function $effect(fn: () => void | (() => void)): void;
declare namespace $effect {
	export function pre(fn: () => void | (() => void)): void;
	export function pending(): number;
	export function tracking(): boolean;
	export function root(fn: () => void | (() => void)): () => void;
}

declare function $props(): any;
declare namespace $props {
	export function id(): string;
}

declare function $bindable<T>(fallback?: T): T;

declare function $inspect<T extends any[]>(
	...values: T
): { with: (fn: (type: "init" | "update", ...values: T) => void) => void };
declare namespace $inspect {
	export function trace(name?: string): void;
}

declare function $host<El extends HTMLElement = HTMLElement>(): El;

// =============================================================================
// Synthetic svelte2ts Helper Types & Functions
// =============================================================================

declare interface __MimirSvelteSnippetReturn {
	readonly __brand: "mimir_svelte_snippet";
}

declare type __MimirSvelteSnippet<Params extends unknown[] = []> = (
	...args: Params
) => __MimirSvelteSnippetReturn;

declare interface __MimirSvelteComponent<
	Props = {},
	Exports = {},
	Bindings extends string = string,
> {
	(internals: unknown, props: Props): Exports;
	readonly __props?: Props;
	readonly __exports?: Exports;
	readonly __bindings?: Bindings;
	__checkBinding?(name: Bindings): void;
}

declare const __mimir_svelte_internals: unknown;
declare function __mimir_svelte_any(x?: any): any;
declare function __mimir_svelte_bindings(): never;
declare function __mimir_svelte_bindings<T extends string>(...names: T[]): T;
declare function __mimir_svelte_fn_component<
	P,
	E,
	B extends string,
>(render: { props: P; exports: E; bindings: B }): __MimirSvelteComponent<P, E, B>;
declare function __mimir_svelte_ensure_snippet(
	snippet:
		| __MimirSvelteSnippetReturn
		| { "{@render ...} must be called with a Snippet": string }
		| null
		| undefined,
): void;
declare function __mimir_svelte_ensure_array<T>(arr: ArrayLike<T>): T[];
declare function __mimir_svelte_ensure_array<K, V>(arr: {
	readonly size: number;
	get(key: K): V | undefined;
	entries(): IterableIterator<[K, V]>;
}): [K, V][];
declare function __mimir_svelte_ensure_array<T>(arr: {
	readonly size: number;
	has(value: T): boolean;
	values(): IterableIterator<T>;
}): T[];
declare function __mimir_svelte_ensure_array<T>(arr: {
	next(): IteratorResult<T, any>;
}): T[];
declare function __mimir_svelte_ensure_array<T>(arr: Iterable<T> & object): T[];
declare function __mimir_svelte_ensure_array(arr: { readonly length: number }): undefined[];
declare function __mimir_svelte_store_get<T>(store: {
	subscribe(run: (value: T) => void, invalidate?: () => void): () => void;
}): T;
declare function __mimir_svelte_get_set<T>(get: () => T, set: (v: T) => void): T;
declare function __mimir_svelte_comp<
	P,
	E,
	B extends string,
>(comp: __MimirSvelteComponent<P, E, B>, props: P): { exports: E; bindings: B };
declare function __mimir_svelte_check_binding<B extends string>(comp: { bindings: B }, name: B): void;
declare function __mimir_svelte_attach<El extends Element>(
	el: El,
	fn: (el: NoInfer<El>) => void | (() => void),
): void;
declare function __mimir_svelte_action<El extends Element>(
	node: El,
	action: (node: NoInfer<El>) => any,
): void;
declare function __mimir_svelte_action_param<El extends Element, P>(
	node: El,
	action: (node: NoInfer<El>, param: P) => any,
	param: P,
): void;
declare function __mimir_svelte_style_val(val: string | number | null | undefined): void;

// =============================================================================
// Typed HTML / DOM Element Attributes & Event Handlers
// =============================================================================

declare type __MimirSvelteEventHandler<E extends Event = Event, T extends EventTarget = Element> = (
	event: E & { currentTarget: EventTarget & T },
) => any;

declare interface __MimirSvelteHTMLAttrs<T extends EventTarget = HTMLElement> {
	id?: string | null | undefined;
	class?: any;
	style?: string | null | undefined;
	title?: string | null | undefined;
	role?: string | null | undefined;
	tabindex?: number | string | null | undefined;
	hidden?: boolean | string | null | undefined;
	draggable?: boolean | "true" | "false" | null | undefined;
	contenteditable?: boolean | string | null | undefined;
	slot?: string | null | undefined;
	dir?: string | null | undefined;
	lang?: string | null | undefined;
	autofocus?: boolean | null | undefined;
	inert?: boolean | null | undefined;
	popover?: boolean | string | null | undefined;

	"aria-activedescendant"?: string | null | undefined;
	"aria-atomic"?: boolean | "true" | "false" | null | undefined;
	"aria-autocomplete"?: "none" | "inline" | "list" | "both" | null | undefined;
	"aria-busy"?: boolean | "true" | "false" | null | undefined;
	"aria-checked"?: boolean | "true" | "false" | "mixed" | null | undefined;
	"aria-colcount"?: number | string | null | undefined;
	"aria-colindex"?: number | string | null | undefined;
	"aria-colspan"?: number | string | null | undefined;
	"aria-controls"?: string | null | undefined;
	"aria-current"?: boolean | "true" | "false" | "page" | "step" | "location" | "date" | "time" | null | undefined;
	"aria-describedby"?: string | null | undefined;
	"aria-details"?: string | null | undefined;
	"aria-disabled"?: boolean | "true" | "false" | null | undefined;
	"aria-errormessage"?: string | null | undefined;
	"aria-expanded"?: boolean | "true" | "false" | null | undefined;
	"aria-flowto"?: string | null | undefined;
	"aria-haspopup"?: boolean | "true" | "false" | "menu" | "listbox" | "tree" | "grid" | "dialog" | null | undefined;
	"aria-hidden"?: boolean | "true" | "false" | null | undefined;
	"aria-invalid"?: boolean | "true" | "false" | "grammar" | "spelling" | null | undefined;
	"aria-keyshortcuts"?: string | null | undefined;
	"aria-label"?: string | null | undefined;
	"aria-labelledby"?: string | null | undefined;
	"aria-level"?: number | string | null | undefined;
	"aria-live"?: "off" | "assertive" | "polite" | null | undefined;
	"aria-modal"?: boolean | "true" | "false" | null | undefined;
	"aria-multiline"?: boolean | "true" | "false" | null | undefined;
	"aria-multiselectable"?: boolean | "true" | "false" | null | undefined;
	"aria-orientation"?: "horizontal" | "vertical" | null | undefined;
	"aria-owns"?: string | null | undefined;
	"aria-placeholder"?: string | null | undefined;
	"aria-posinset"?: number | string | null | undefined;
	"aria-pressed"?: boolean | "true" | "false" | "mixed" | null | undefined;
	"aria-readonly"?: boolean | "true" | "false" | null | undefined;
	"aria-required"?: boolean | "true" | "false" | null | undefined;
	"aria-roledescription"?: string | null | undefined;
	"aria-rowcount"?: number | string | null | undefined;
	"aria-rowindex"?: number | string | null | undefined;
	"aria-rowspan"?: number | string | null | undefined;
	"aria-selected"?: boolean | "true" | "false" | null | undefined;
	"aria-setsize"?: number | string | null | undefined;
	"aria-sort"?: "none" | "ascending" | "descending" | "other" | null | undefined;
	"aria-valuemax"?: number | string | null | undefined;
	"aria-valuemin"?: number | string | null | undefined;
	"aria-valuenow"?: number | string | null | undefined;
	"aria-valuetext"?: string | null | undefined;

	onclick?: __MimirSvelteEventHandler<MouseEvent, T> | null | undefined;
	ondblclick?: __MimirSvelteEventHandler<MouseEvent, T> | null | undefined;
	oninput?: __MimirSvelteEventHandler<InputEvent, T> | null | undefined;
	onchange?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	onsubmit?: __MimirSvelteEventHandler<SubmitEvent, T> | null | undefined;
	onkeydown?: __MimirSvelteEventHandler<KeyboardEvent, T> | null | undefined;
	onkeyup?: __MimirSvelteEventHandler<KeyboardEvent, T> | null | undefined;
	onkeypress?: __MimirSvelteEventHandler<KeyboardEvent, T> | null | undefined;
	onfocus?: __MimirSvelteEventHandler<FocusEvent, T> | null | undefined;
	onblur?: __MimirSvelteEventHandler<FocusEvent, T> | null | undefined;
	onmouseenter?: __MimirSvelteEventHandler<MouseEvent, T> | null | undefined;
	onmouseleave?: __MimirSvelteEventHandler<MouseEvent, T> | null | undefined;
	onmousemove?: __MimirSvelteEventHandler<MouseEvent, T> | null | undefined;
	onmousedown?: __MimirSvelteEventHandler<MouseEvent, T> | null | undefined;
	onmouseup?: __MimirSvelteEventHandler<MouseEvent, T> | null | undefined;
	onpointerdown?: __MimirSvelteEventHandler<PointerEvent, T> | null | undefined;
	onpointerup?: __MimirSvelteEventHandler<PointerEvent, T> | null | undefined;
	onpointermove?: __MimirSvelteEventHandler<PointerEvent, T> | null | undefined;
	onscroll?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	onwheel?: __MimirSvelteEventHandler<WheelEvent, T> | null | undefined;
	onerror?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	onload?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	ontouchstart?: __MimirSvelteEventHandler<TouchEvent, T> | null | undefined;
	ontouchend?: __MimirSvelteEventHandler<TouchEvent, T> | null | undefined;
	oncontextmenu?: __MimirSvelteEventHandler<MouseEvent, T> | null | undefined;
	ondrag?: __MimirSvelteEventHandler<DragEvent, T> | null | undefined;
	ondragstart?: __MimirSvelteEventHandler<DragEvent, T> | null | undefined;
	ondragend?: __MimirSvelteEventHandler<DragEvent, T> | null | undefined;
	ondragover?: __MimirSvelteEventHandler<DragEvent, T> | null | undefined;
	ondrop?: __MimirSvelteEventHandler<DragEvent, T> | null | undefined;
	oncopy?: __MimirSvelteEventHandler<ClipboardEvent, T> | null | undefined;
	oncut?: __MimirSvelteEventHandler<ClipboardEvent, T> | null | undefined;
	onpaste?: __MimirSvelteEventHandler<ClipboardEvent, T> | null | undefined;
	onreset?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	oninvalid?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	onselect?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	onanimationstart?: __MimirSvelteEventHandler<AnimationEvent, T> | null | undefined;
	onanimationend?: __MimirSvelteEventHandler<AnimationEvent, T> | null | undefined;
	ontransitionend?: __MimirSvelteEventHandler<TransitionEvent, T> | null | undefined;
}

declare interface __MimirSvelteInputAttrs extends __MimirSvelteHTMLAttrs<HTMLInputElement> {
	value?: string | number | null | undefined;
	checked?: boolean | null | undefined;
	disabled?: boolean | null | undefined;
	type?: string | null | undefined;
	name?: string | null | undefined;
	placeholder?: string | null | undefined;
	min?: number | string | null | undefined;
	max?: number | string | null | undefined;
	step?: number | string | null | undefined;
	readonly?: boolean | null | undefined;
	required?: boolean | null | undefined;
	multiple?: boolean | null | undefined;
	files?: FileList | null | undefined;
	indeterminate?: boolean | null | undefined;
	accept?: string | null | undefined;
	autocomplete?: string | null | undefined;
	pattern?: string | null | undefined;
	maxlength?: number | null | undefined;
	minlength?: number | null | undefined;
	size?: number | null | undefined;
	list?: string | null | undefined;
}

declare interface __MimirSvelteTextareaAttrs extends __MimirSvelteHTMLAttrs<HTMLTextAreaElement> {
	value?: string | null | undefined;
	disabled?: boolean | null | undefined;
	name?: string | null | undefined;
	placeholder?: string | null | undefined;
	readonly?: boolean | null | undefined;
	required?: boolean | null | undefined;
	rows?: number | null | undefined;
	cols?: number | null | undefined;
	maxlength?: number | null | undefined;
	minlength?: number | null | undefined;
	wrap?: string | null | undefined;
	autocomplete?: string | null | undefined;
}

declare interface __MimirSvelteSelectAttrs extends __MimirSvelteHTMLAttrs<HTMLSelectElement> {
	value?: any;
	disabled?: boolean | null | undefined;
	name?: string | null | undefined;
	required?: boolean | null | undefined;
	multiple?: boolean | null | undefined;
	size?: number | null | undefined;
	autocomplete?: string | null | undefined;
}

declare interface __MimirSvelteOptionAttrs extends __MimirSvelteHTMLAttrs<HTMLOptionElement> {
	value?: any;
	disabled?: boolean | null | undefined;
	selected?: boolean | null | undefined;
	label?: string | null | undefined;
}

declare interface __MimirSvelteButtonAttrs extends __MimirSvelteHTMLAttrs<HTMLButtonElement> {
	disabled?: boolean | null | undefined;
	name?: string | null | undefined;
	type?: "submit" | "reset" | "button" | null | undefined;
	value?: string | number | null | undefined;
	form?: string | null | undefined;
	formaction?: string | null | undefined;
	formnovalidate?: boolean | null | undefined;
}

declare interface __MimirSvelteAnchorAttrs extends __MimirSvelteHTMLAttrs<HTMLAnchorElement> {
	href?: string | null | undefined;
	target?: string | null | undefined;
	rel?: string | null | undefined;
	download?: any;
	hreflang?: string | null | undefined;
	type?: string | null | undefined;
	referrerpolicy?: string | null | undefined;
}

declare interface __MimirSvelteImgAttrs extends __MimirSvelteHTMLAttrs<HTMLImageElement> {
	src?: string | null | undefined;
	alt?: string | null | undefined;
	width?: number | string | null | undefined;
	height?: number | string | null | undefined;
	loading?: "eager" | "lazy" | null | undefined;
	decoding?: "async" | "auto" | "sync" | null | undefined;
	srcset?: string | null | undefined;
	sizes?: string | null | undefined;
	crossorigin?: string | null | undefined;
	referrerpolicy?: string | null | undefined;
}

declare interface __MimirSvelteFormAttrs extends __MimirSvelteHTMLAttrs<HTMLFormElement> {
	action?: string | null | undefined;
	method?: string | null | undefined;
	name?: string | null | undefined;
	enctype?: string | null | undefined;
	novalidate?: boolean | null | undefined;
	target?: string | null | undefined;
	autocomplete?: string | null | undefined;
}

declare interface __MimirSvelteLabelAttrs extends __MimirSvelteHTMLAttrs<HTMLLabelElement> {
	for?: string | null | undefined;
}

declare interface __MimirSvelteDialogAttrs extends __MimirSvelteHTMLAttrs<HTMLDialogElement> {
	open?: boolean | null | undefined;
}

declare interface __MimirSvelteCanvasAttrs extends __MimirSvelteHTMLAttrs<HTMLCanvasElement> {
	width?: number | string | null | undefined;
	height?: number | string | null | undefined;
}

declare interface __MimirSvelteVideoAttrs extends __MimirSvelteHTMLAttrs<HTMLVideoElement> {
	src?: string | null | undefined;
	width?: number | string | null | undefined;
	height?: number | string | null | undefined;
	poster?: string | null | undefined;
	autoplay?: boolean | null | undefined;
	controls?: boolean | null | undefined;
	loop?: boolean | null | undefined;
	muted?: boolean | null | undefined;
	playsinline?: boolean | null | undefined;
	preload?: string | null | undefined;
	crossorigin?: string | null | undefined;
	currentTime?: number | null | undefined;
	volume?: number | null | undefined;
	playbackRate?: number | null | undefined;
	paused?: boolean | null | undefined;
}

declare interface __MimirSvelteAudioAttrs extends __MimirSvelteHTMLAttrs<HTMLAudioElement> {
	src?: string | null | undefined;
	autoplay?: boolean | null | undefined;
	controls?: boolean | null | undefined;
	loop?: boolean | null | undefined;
	muted?: boolean | null | undefined;
	preload?: string | null | undefined;
	crossorigin?: string | null | undefined;
	currentTime?: number | null | undefined;
	volume?: number | null | undefined;
	playbackRate?: number | null | undefined;
	paused?: boolean | null | undefined;
}

declare interface __MimirSvelteSVGAttrs<T extends EventTarget = SVGElement> extends __MimirSvelteHTMLAttrs<T> {
	viewBox?: string | null | undefined;
	xmlns?: string | null | undefined;
	width?: number | string | null | undefined;
	height?: number | string | null | undefined;
	fill?: string | null | undefined;
	stroke?: string | null | undefined;
	d?: string | null | undefined;
	cx?: number | string | null | undefined;
	cy?: number | string | null | undefined;
	r?: number | string | null | undefined;
	x?: number | string | null | undefined;
	y?: number | string | null | undefined;
	transform?: string | null | undefined;
	[key: string]: any;
}

declare interface __MimirSvelteWindowAttrs extends __MimirSvelteHTMLAttrs<Window> {
	onresize?: __MimirSvelteEventHandler<UIEvent, Window> | null | undefined;
	onhashchange?: __MimirSvelteEventHandler<Event, Window> | null | undefined;
	onpopstate?: __MimirSvelteEventHandler<Event, Window> | null | undefined;
	onbeforeunload?: __MimirSvelteEventHandler<Event, Window> | null | undefined;
	ononline?: __MimirSvelteEventHandler<Event, Window> | null | undefined;
	onoffline?: __MimirSvelteEventHandler<Event, Window> | null | undefined;
	onstorage?: __MimirSvelteEventHandler<Event, Window> | null | undefined;
	innerWidth?: number | null | undefined;
	innerHeight?: number | null | undefined;
	outerWidth?: number | null | undefined;
	outerHeight?: number | null | undefined;
	scrollX?: number | null | undefined;
	scrollY?: number | null | undefined;
	online?: boolean | null | undefined;
	devicePixelRatio?: number | null | undefined;
}

declare interface __MimirSvelteDocumentAttrs extends __MimirSvelteHTMLAttrs<Document> {
	onvisibilitychange?: __MimirSvelteEventHandler<Event, Document> | null | undefined;
	onselectionchange?: __MimirSvelteEventHandler<Event, Document> | null | undefined;
	onfullscreenchange?: __MimirSvelteEventHandler<Event, Document> | null | undefined;
}

declare interface __MimirSvelteBoundaryAttrs {
	onerror?: (error: unknown, reset: () => void) => void;
	failed?: __MimirSvelteSnippet<[error: unknown, reset: () => void]>;
	pending?: __MimirSvelteSnippet<[]>;
}

declare interface __MimirSvelteElements {
	a: __MimirSvelteAnchorAttrs;
	article: __MimirSvelteHTMLAttrs<HTMLElement>;
	aside: __MimirSvelteHTMLAttrs<HTMLElement>;
	audio: __MimirSvelteAudioAttrs;
	br: __MimirSvelteHTMLAttrs<HTMLElement>;
	button: __MimirSvelteButtonAttrs;
	canvas: __MimirSvelteCanvasAttrs;
	code: __MimirSvelteHTMLAttrs<HTMLElement>;
	dialog: __MimirSvelteDialogAttrs;
	div: __MimirSvelteHTMLAttrs<HTMLDivElement>;
	footer: __MimirSvelteHTMLAttrs<HTMLElement>;
	form: __MimirSvelteFormAttrs;
	h1: __MimirSvelteHTMLAttrs<HTMLHeadingElement>;
	h2: __MimirSvelteHTMLAttrs<HTMLHeadingElement>;
	h3: __MimirSvelteHTMLAttrs<HTMLHeadingElement>;
	h4: __MimirSvelteHTMLAttrs<HTMLHeadingElement>;
	h5: __MimirSvelteHTMLAttrs<HTMLHeadingElement>;
	h6: __MimirSvelteHTMLAttrs<HTMLHeadingElement>;
	header: __MimirSvelteHTMLAttrs<HTMLElement>;
	hr: __MimirSvelteHTMLAttrs<HTMLElement>;
	iframe: __MimirSvelteHTMLAttrs<HTMLIFrameElement> & { src?: string | null | undefined; name?: string | null | undefined; width?: number | string | null | undefined; height?: number | string | null | undefined };
	img: __MimirSvelteImgAttrs;
	input: __MimirSvelteInputAttrs;
	label: __MimirSvelteLabelAttrs;
	li: __MimirSvelteHTMLAttrs<HTMLLIElement>;
	main: __MimirSvelteHTMLAttrs<HTMLElement>;
	nav: __MimirSvelteHTMLAttrs<HTMLElement>;
	ol: __MimirSvelteHTMLAttrs<HTMLOListElement>;
	option: __MimirSvelteOptionAttrs;
	p: __MimirSvelteHTMLAttrs<HTMLParagraphElement>;
	pre: __MimirSvelteHTMLAttrs<HTMLElement>;
	section: __MimirSvelteHTMLAttrs<HTMLElement>;
	select: __MimirSvelteSelectAttrs;
	span: __MimirSvelteHTMLAttrs<HTMLSpanElement>;
	strong: __MimirSvelteHTMLAttrs<HTMLElement>;
	em: __MimirSvelteHTMLAttrs<HTMLElement>;
	table: __MimirSvelteHTMLAttrs<HTMLTableElement>;
	tbody: __MimirSvelteHTMLAttrs<HTMLTableSectionElement>;
	td: __MimirSvelteHTMLAttrs<HTMLTableCellElement>;
	textarea: __MimirSvelteTextareaAttrs;
	tfoot: __MimirSvelteHTMLAttrs<HTMLTableSectionElement>;
	th: __MimirSvelteHTMLAttrs<HTMLTableCellElement>;
	thead: __MimirSvelteHTMLAttrs<HTMLTableSectionElement>;
	tr: __MimirSvelteHTMLAttrs<HTMLTableRowElement>;
	ul: __MimirSvelteHTMLAttrs<HTMLUListElement>;
	video: __MimirSvelteVideoAttrs;
	svg: __MimirSvelteSVGAttrs<SVGElement>;
	path: __MimirSvelteSVGAttrs<SVGElement>;
	circle: __MimirSvelteSVGAttrs<SVGElement>;
	rect: __MimirSvelteSVGAttrs<SVGElement>;
	g: __MimirSvelteSVGAttrs<SVGElement>;
	"svelte:window": __MimirSvelteWindowAttrs;
	"svelte:document": __MimirSvelteDocumentAttrs;
	"svelte:body": __MimirSvelteHTMLAttrs<HTMLElement>;
	"svelte:head": __MimirSvelteHTMLAttrs<HTMLElement>;
	"svelte:boundary": __MimirSvelteBoundaryAttrs;
}

declare interface __MimirSvelteElementInstance {
	a: HTMLAnchorElement;
	audio: HTMLAudioElement;
	button: HTMLButtonElement;
	canvas: HTMLCanvasElement;
	dialog: HTMLDialogElement;
	div: HTMLDivElement;
	form: HTMLFormElement;
	h1: HTMLHeadingElement;
	h2: HTMLHeadingElement;
	h3: HTMLHeadingElement;
	h4: HTMLHeadingElement;
	h5: HTMLHeadingElement;
	h6: HTMLHeadingElement;
	iframe: HTMLIFrameElement;
	img: HTMLImageElement;
	input: HTMLInputElement;
	label: HTMLLabelElement;
	li: HTMLLIElement;
	ol: HTMLOListElement;
	option: HTMLOptionElement;
	p: HTMLParagraphElement;
	select: HTMLSelectElement;
	span: HTMLSpanElement;
	table: HTMLTableElement;
	tbody: HTMLTableSectionElement;
	td: HTMLTableCellElement;
	textarea: HTMLTextAreaElement;
	tfoot: HTMLTableSectionElement;
	th: HTMLTableCellElement;
	thead: HTMLTableSectionElement;
	tr: HTMLTableRowElement;
	ul: HTMLUListElement;
	video: HTMLVideoElement;
	svg: SVGElement;
	path: SVGElement;
	circle: SVGElement;
	rect: SVGElement;
	g: SVGElement;
	"svelte:window": Window;
	"svelte:document": Document;
	"svelte:body": HTMLElement;
	"svelte:head": HTMLElement;
	"svelte:boundary": HTMLElement;
}

declare interface __MimirSvelteCustomElementAttrs extends __MimirSvelteHTMLAttrs<HTMLElement> {
	[key: string]: any;
}

declare function __mimir_svelte_el<K extends keyof __MimirSvelteElements>(
	tag: K,
	attrs?: __MimirSvelteElements[K],
): K extends keyof __MimirSvelteElementInstance ? __MimirSvelteElementInstance[K] : HTMLElement;
declare function __mimir_svelte_el(
	tag: ` + "`${string}-${string}`" + `,
	attrs?: __MimirSvelteCustomElementAttrs,
): HTMLElement;
declare function __mimir_svelte_el(
	tag: string,
	attrs?: __MimirSvelteHTMLAttrs<HTMLElement>,
): HTMLElement;

// =============================================================================
// Ambient Module Declarations
// =============================================================================

declare module "svelte" {
	export interface Snippet<Parameters extends unknown[] = []> {
		(this: void, ...args: Parameters): __MimirSvelteSnippetReturn;
	}

	export interface Component<
		Props extends Record<string, any> = {},
		Exports extends Record<string, any> = {},
		Bindings extends PropertyKey = string,
	> {
		(internals: unknown, props: Props): Exports;
		readonly __props?: Props;
		readonly __exports?: Exports;
		readonly __bindings?: Bindings;
		__checkBinding?(name: Bindings): void;
	}

	export type ComponentProps<Comp extends Component<any, any, any>> =
		Comp extends Component<infer Props, any, any> ? Props : never;

	export type ComponentExports<Comp extends Component<any, any, any>> =
		Comp extends Component<any, infer Exports, any> ? Exports : never;

	export interface MountDOMOptions {
		target: Document | Element | ShadowRoot;
		anchor?: Node;
	}

	export interface MountRenderer<TNode = any> {
		createElement(type: string): TNode;
	}

	export type MountRendererTarget<R> = R extends MountRenderer<infer T> ? T : never;
	export type MountRendererAnchor<R> = R extends MountRenderer<infer T> ? T : never;

	export type MountOptions<
		Props extends Record<string, any> = Record<string, any>,
		Renderer = undefined,
	> = (Renderer extends undefined
		? MountDOMOptions
		: Renderer extends MountRenderer
			? {
				renderer: Renderer;
				target: MountRendererTarget<Renderer>;
				anchor?: MountRendererAnchor<Renderer>;
			}
			: MountDOMOptions) & {
		events?: Record<string, (e: any) => any>;
		context?: Map<any, any>;
		intro?: boolean;
		transformError?: (error: unknown) => unknown | Promise<unknown>;
	} & ({} extends Props ? { props?: Props } : { props: Props });

	export function mount<
		Props extends Record<string, any>,
		Exports extends Record<string, any>,
		Renderer = undefined,
	>(
		component: Component<Props, Exports, any>,
		options: MountOptions<Props, Renderer>,
	): Exports;
	export function unmount(component: Record<string, any>, options?: { outro?: boolean }): Promise<void>;
	export function hydrate<
		Props extends Record<string, any>,
		Exports extends Record<string, any>,
		Renderer = undefined,
	>(
		component: Component<Props, Exports, any>,
		options: MountOptions<Props, Renderer>,
	): Exports;
	export function onMount(fn: () => void | (() => void) | Promise<void>): void;
	export function onDestroy(fn: () => void): void;
	export function tick(): Promise<void>;
	export function untrack<T>(fn: () => T): T;
	export function createContext<T>(): [() => T, (context: T) => T];
	export function getContext<T>(key: any): T;
	export function setContext<T>(key: any, context: T): T;
	export function hasContext(key: any): boolean;
	export function getAllContexts<T extends Map<any, any> = Map<any, any>>(): T;
	export function flushSync<T = void>(fn?: () => T): T;
}

declare module "svelte/store" {
	export type Subscriber<T> = (value: T) => void;
	export type Unsubscriber = () => void;
	export type Updater<T> = (value: T) => T;
	export type StartStopNotifier<T> = (
		set: Subscriber<T>,
		update: (fn: Updater<T>) => void,
	) => void | Unsubscriber;

	export interface Readable<T> {
		subscribe(this: void, run: Subscriber<T>, invalidate?: () => void): Unsubscriber;
	}

	export interface Writable<T> extends Readable<T> {
		set(this: void, value: T): void;
		update(this: void, updater: Updater<T>): void;
	}

	export function writable<T>(value?: T, start?: StartStopNotifier<T>): Writable<T>;
	export function readable<T>(value?: T, start?: StartStopNotifier<T>): Readable<T>;
	export function derived<S extends Readable<any>, T>(
		stores: S,
		fn: (values: S extends Readable<infer U> ? U : never) => T,
		initial_value?: T,
	): Readable<T>;
	export function derived<T>(
		stores: Readable<any>[],
		fn: (values: any[]) => T,
		initial_value?: T,
	): Readable<T>;
	export function readonly<T>(store: Readable<T>): Readable<T>;
	export function get<T>(store: Readable<T>): T;
}

declare module "svelte/reactivity" {
	export class SvelteSet<T> implements Set<T> {
		constructor(value?: Iterable<T> | null);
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

	export class SvelteMap<K, V> implements Map<K, V> {
		constructor(value?: Iterable<readonly [K, V]> | null);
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

	export class SvelteURL extends URL {}
	export class SvelteURLSearchParams extends URLSearchParams {}
	export class SvelteDate extends Date {}

	export function createSubscriber(start: (update: () => void) => void | (() => void)): () => void;
}

declare module "svelte/elements" {
	export type EventHandler<E extends Event = Event, T extends EventTarget = Element> =
		__MimirSvelteEventHandler<E, T>;
	export type MouseEventHandler<T extends EventTarget> = EventHandler<MouseEvent, T>;
	export type KeyboardEventHandler<T extends EventTarget> = EventHandler<KeyboardEvent, T>;
	export type FocusEventHandler<T extends EventTarget> = EventHandler<FocusEvent, T>;
	export type FormEventHandler<T extends EventTarget> = EventHandler<Event, T>;
	export type ChangeEventHandler<T extends EventTarget> = EventHandler<Event, T>;
	export type HTMLAttributes<T extends EventTarget> = __MimirSvelteHTMLAttrs<T>;
	export type SVGAttributes<T extends EventTarget> = __MimirSvelteSVGAttrs<T>;
	export type SvelteHTMLElements = __MimirSvelteElements;
}

declare module "svelte/transition" {
	export interface TransitionConfig {
		delay?: number;
		duration?: number;
		easing?: (t: number) => number;
		css?: (t: number, u: number) => string;
		tick?: (t: number, u: number) => void;
	}

	export interface FadeParams {
		delay?: number;
		duration?: number;
		easing?: (t: number) => number;
	}

	export interface BlurParams extends FadeParams {
		amount?: number | string;
		opacity?: number;
	}

	export interface FlyParams extends FadeParams {
		x?: number | string;
		y?: number | string;
		opacity?: number;
	}

	export interface SlideParams extends FadeParams {
		axis?: "x" | "y";
	}

	export interface ScaleParams extends FadeParams {
		start?: number;
		opacity?: number;
	}

	export interface DrawParams extends FadeParams {
		speed?: number;
	}

	export interface CrossfadeParams extends FadeParams {
		fallback?: (node: Element, params: CrossfadeParams, intro: boolean) => TransitionConfig;
	}

	export function fade(node: Element, params?: FadeParams): TransitionConfig;
	export function blur(node: Element, params?: BlurParams): TransitionConfig;
	export function fly(node: Element, params?: FlyParams): TransitionConfig;
	export function slide(node: Element, params?: SlideParams): TransitionConfig;
	export function scale(node: Element, params?: ScaleParams): TransitionConfig;
	export function draw(node: SVGElement, params?: DrawParams): TransitionConfig;
	export function crossfade(
		params: CrossfadeParams,
	): [
		(node: Element, params: CrossfadeParams & { key: any }) => () => TransitionConfig,
		(node: Element, params: CrossfadeParams & { key: any }) => () => TransitionConfig,
	];
}

declare module "svelte/animate" {
	export interface FlipParams {
		delay?: number;
		duration?: number | ((len: number) => number);
		easing?: (t: number) => number;
	}

	export function flip(
		node: Element,
		animation: { from: any; to: any },
		params?: FlipParams,
	): { delay?: number; duration?: number; easing?: (t: number) => number; css?: (t: number, u: number) => string };
}

declare module "svelte/motion" {
	export interface TweenedOptions<T> {
		delay?: number;
		duration?: number | ((from: T, to: T) => number);
		easing?: (t: number) => number;
		interpolate?: (a: T, b: T) => (t: number) => T;
	}

	export interface SpringOpts {
		stiffness?: number;
		damping?: number;
		precision?: number;
	}

	export class Tween<T> {
		constructor(value: T, options?: TweenedOptions<T>);
		static of<U>(fn: () => U, options?: TweenedOptions<U>): Tween<U>;
		set(value: T, options?: TweenedOptions<T>): Promise<void>;
		target: T;
		readonly current: T;
	}

	export class Spring<T> {
		constructor(value: T, options?: SpringOpts);
		static of<U>(fn: () => U, options?: SpringOpts): Spring<U>;
		set(value: T, options?: { instant?: boolean; preserveMomentum?: number }): Promise<void>;
		target: T;
		readonly current: T;
		stiffness: number;
		damping: number;
		precision: number;
	}

	export function tweened<T>(
		value?: T,
		defaults?: TweenedOptions<T>,
	): {
		subscribe(run: (value: T) => void): () => void;
		set(value: T, opts?: TweenedOptions<T>): Promise<void>;
		update(updater: (target_value: T, value: T) => T, opts?: TweenedOptions<T>): Promise<void>;
	};

	export function spring<T = any>(
		value?: T,
		opts?: SpringOpts,
	): {
		subscribe(run: (value: T) => void): () => void;
		set(new_value: T, opts?: { hard?: any; soft?: string | number | boolean }): Promise<void>;
		update(updater: (target_value: T, value: T) => T, opts?: { hard?: any; soft?: string | number | boolean }): Promise<void>;
		stiffness: number;
		damping: number;
		precision: number;
	};
}

declare module "svelte/attachments" {
	export type Attachment<T extends EventTarget = Element> = (element: T) => void | (() => void);
	export function createAttachmentKey(): symbol;
}
`
