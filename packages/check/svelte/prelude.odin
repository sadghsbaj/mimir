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

interface CompositionEvent extends UIEvent {
	readonly data: string;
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

interface ToggleEvent extends Event {
	readonly oldState: string;
	readonly newState: string;
}

interface FileList {
	readonly length: number;
}

interface SVGElement extends Element {}
interface SVGSVGElement extends SVGElement {}
interface SVGGElement extends SVGElement {}
interface SVGDefsElement extends SVGElement {}
interface SVGSymbolElement extends SVGElement {}
interface SVGUseElement extends SVGElement {}
interface SVGPathElement extends SVGElement {}
interface SVGLineElement extends SVGElement {}
interface SVGRectElement extends SVGElement {}
interface SVGCircleElement extends SVGElement {}
interface SVGEllipseElement extends SVGElement {}
interface SVGPolygonElement extends SVGElement {}
interface SVGPolylineElement extends SVGElement {}
interface SVGTextElement extends SVGElement {}
interface SVGTSpanElement extends SVGElement {}
interface SVGTextPathElement extends SVGElement {}
interface SVGImageElement extends SVGElement {}
interface SVGForeignObjectElement extends SVGElement {}
interface SVGClipPathElement extends SVGElement {}
interface SVGMaskElement extends SVGElement {}
interface SVGPatternElement extends SVGElement {}
interface SVGMarkerElement extends SVGElement {}
interface SVGLinearGradientElement extends SVGElement {}
interface SVGRadialGradientElement extends SVGElement {}
interface SVGStopElement extends SVGElement {}
interface SVGFilterElement extends SVGElement {}
interface SVGDescElement extends SVGElement {}
interface SVGMetadataElement extends SVGElement {}
interface SVGSwitchElement extends SVGElement {}
interface SVGViewElement extends SVGElement {}
interface SVGAnimateElement extends SVGElement {}
interface SVGAnimateMotionElement extends SVGElement {}
interface SVGAnimateTransformElement extends SVGElement {}
interface SVGMPathElement extends SVGElement {}
interface SVGSetElement extends SVGElement {}
interface SVGFEBlendElement extends SVGElement {}
interface SVGFEColorMatrixElement extends SVGElement {}
interface SVGFEComponentTransferElement extends SVGElement {}
interface SVGFECompositeElement extends SVGElement {}
interface SVGFEConvolveMatrixElement extends SVGElement {}
interface SVGFEDiffuseLightingElement extends SVGElement {}
interface SVGFEDisplacementMapElement extends SVGElement {}
interface SVGFEDistantLightElement extends SVGElement {}
interface SVGFEDropShadowElement extends SVGElement {}
interface SVGFEFloodElement extends SVGElement {}
interface SVGFEFuncAElement extends SVGElement {}
interface SVGFEFuncBElement extends SVGElement {}
interface SVGFEFuncGElement extends SVGElement {}
interface SVGFEFuncRElement extends SVGElement {}
interface SVGFEGaussianBlurElement extends SVGElement {}
interface SVGFEImageElement extends SVGElement {}
interface SVGFEMergeElement extends SVGElement {}
interface SVGFEMergeNodeElement extends SVGElement {}
interface SVGFEMorphologyElement extends SVGElement {}
interface SVGFEOffsetElement extends SVGElement {}
interface SVGFEPointLightElement extends SVGElement {}
interface SVGFESpecularLightingElement extends SVGElement {}
interface SVGFESpotLightElement extends SVGElement {}
interface SVGFETileElement extends SVGElement {}
interface SVGFETurbulenceElement extends SVGElement {}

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

interface HTMLDetailsElement extends HTMLElement {
	open: boolean;
}

interface HTMLFieldSetElement extends HTMLElement {
	disabled: boolean;
	name: string;
}

interface HTMLProgressElement extends HTMLElement {
	max: number;
	value: number;
}

interface HTMLMeterElement extends HTMLElement {
	value: number;
	min: number;
	max: number;
	low: number;
	high: number;
	optimum: number;
}

interface HTMLOutputElement extends HTMLElement {
	value: string;
	name: string;
}

interface HTMLOptGroupElement extends HTMLElement {
	disabled: boolean;
	label: string;
}

interface HTMLSourceElement extends HTMLElement {
	src: string;
	srcset: string;
	sizes: string;
	media: string;
	type: string;
}

interface HTMLTableColElement extends HTMLElement {
	span: number;
}

interface HTMLTimeElement extends HTMLElement {
	dateTime: string;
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
interface HTMLTableCellElement extends HTMLElement {
	colSpan: number;
	rowSpan: number;
	headers: string;
	abbr: string;
	scope: string;
}
interface HTMLIFrameElement extends HTMLElement {
	src: string;
	name: string;
}
interface HTMLTrackElement extends HTMLElement {
	kind: string;
	src: string;
	srclang: string;
	label: string;
	default: boolean;
}
interface HTMLAreaElement extends HTMLElement {
	alt: string;
	coords: string;
	href: string;
	shape: string;
	target: string;
	rel: string;
}
interface HTMLBaseElement extends HTMLElement {
	href: string;
	target: string;
}
interface HTMLBodyElement extends HTMLElement {}
interface HTMLDataElement extends HTMLElement {
	value: string;
}
interface HTMLEmbedElement extends HTMLElement {
	src: string;
	type: string;
	width: string;
	height: string;
}
interface HTMLHeadElement extends HTMLElement {}
interface HTMLHtmlElement extends HTMLElement {}
interface HTMLLinkElement extends HTMLElement {
	href: string;
	rel: string;
	as: string;
	media: string;
	type: string;
	disabled: boolean;
}
interface HTMLMapElement extends HTMLElement {
	name: string;
}
interface HTMLMetaElement extends HTMLElement {
	name: string;
	content: string;
	httpEquiv: string;
	media: string;
}
interface HTMLObjectElement extends HTMLElement {
	data: string;
	type: string;
	name: string;
	width: string;
	height: string;
}
interface HTMLParamElement extends HTMLElement {
	name: string;
	value: string;
}
interface HTMLSlotElement extends HTMLElement {
	name: string;
}
interface MathMLElement extends Element {}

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

declare type __MimirSvelteSnippetReturn = ReturnType<import("svelte").Snippet>;

declare type __MimirSvelteSnippet<Params extends unknown[] = []> = (
	...args: Params
) => __MimirSvelteSnippetReturn;

declare type __MimirSvelteNonUndefined<T> = T extends undefined ? never : T;

declare type __MimirSvelteComponentExports<Props = {}, Exports = {}> = {
	$on?(type: string, callback: (e: any) => void): () => void;
	$set?(props: { [K in keyof Props]?: Props[K] }): void;
} & Exports;

declare type __MimirSvelteComponent<
	Props extends { [key: string]: any } = {},
	Exports extends { [key: string]: any } = {},
	Bindings extends string | number | symbol = string,
> = import("svelte").Component<Props, Exports, Bindings>;

declare const __mimir_svelte_internals: any;
declare function __mimir_svelte_any(x?: any): any;
declare function __mimir_svelte_bindings(): never;
declare function __mimir_svelte_bindings<T extends string>(...names: T[]): T;
declare function __mimir_svelte_fn_component<
	P extends { [key: string]: any },
	E extends { [key: string]: any },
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
	P extends { [key: string]: any },
	E extends { [key: string]: any },
	B extends string,
>(comp: __MimirSvelteComponent<P, E, B>, props: P): { exports: E; bindings: B };
declare function __mimir_svelte_check_binding<Comp>(
	comp: Comp,
	name: "z_$$bindings" extends keyof Comp
		? __MimirSvelteNonUndefined<Comp["z_$$bindings"]>
		: string | number | symbol,
): void;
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
	spellcheck?: boolean | "true" | "false" | null | undefined;
	translate?: "yes" | "no" | "" | null | undefined;
	inputmode?: "none" | "text" | "tel" | "url" | "email" | "numeric" | "decimal" | "search" | null | undefined;
	enterkeyhint?: "enter" | "done" | "go" | "next" | "previous" | "search" | "send" | null | undefined;
	autocapitalize?: string | null | undefined;
	autocorrect?: "on" | "off" | "" | null | undefined;
	accesskey?: string | null | undefined;
	contextmenu?: string | null | undefined;
	elementtiming?: string | null | undefined;
	placeholder?: string | null | undefined;
	writingsuggestions?: boolean | "true" | "false" | null | undefined;
	radiogroup?: string | null | undefined;
	about?: string | null | undefined;
	datatype?: string | null | undefined;
	inlist?: any;
	prefix?: string | null | undefined;
	property?: string | null | undefined;
	resource?: string | null | undefined;
	typeof?: string | null | undefined;
	vocab?: string | null | undefined;
	autosave?: string | null | undefined;
	color?: string | null | undefined;
	itemprop?: string | null | undefined;
	itemscope?: boolean | null | undefined;
	itemtype?: string | null | undefined;
	itemid?: string | null | undefined;
	itemref?: string | null | undefined;
	results?: number | null | undefined;
	security?: string | null | undefined;
	unselectable?: "on" | "off" | null | undefined;
	xmlns?: string | null | undefined;
	children?: any;
	part?: string | null | undefined;
	is?: string | null | undefined;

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
	onscroll?: __MimirSvelteEventHandler<UIEvent, T> | null | undefined;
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
	onanimationiteration?: __MimirSvelteEventHandler<AnimationEvent, T> | null | undefined;
	onanimationcancel?: __MimirSvelteEventHandler<AnimationEvent, T> | null | undefined;
	ontransitionstart?: __MimirSvelteEventHandler<TransitionEvent, T> | null | undefined;
	ontransitionrun?: __MimirSvelteEventHandler<TransitionEvent, T> | null | undefined;
	ontransitionend?: __MimirSvelteEventHandler<TransitionEvent, T> | null | undefined;
	ontransitioncancel?: __MimirSvelteEventHandler<TransitionEvent, T> | null | undefined;
	oncancel?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	onclose?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	ontoggle?: __MimirSvelteEventHandler<ToggleEvent, T> | null | undefined;
	onbeforetoggle?: __MimirSvelteEventHandler<ToggleEvent, T> | null | undefined;
	onfocusin?: __MimirSvelteEventHandler<FocusEvent, T> | null | undefined;
	onfocusout?: __MimirSvelteEventHandler<FocusEvent, T> | null | undefined;
	onpointerenter?: __MimirSvelteEventHandler<PointerEvent, T> | null | undefined;
	onpointerleave?: __MimirSvelteEventHandler<PointerEvent, T> | null | undefined;
	onpointercancel?: __MimirSvelteEventHandler<PointerEvent, T> | null | undefined;
	onbeforeinput?: __MimirSvelteEventHandler<InputEvent, T> | null | undefined;
	oncompositionstart?: __MimirSvelteEventHandler<CompositionEvent, T> | null | undefined;
	oncompositionupdate?: __MimirSvelteEventHandler<CompositionEvent, T> | null | undefined;
	oncompositionend?: __MimirSvelteEventHandler<CompositionEvent, T> | null | undefined;
	ondragenter?: __MimirSvelteEventHandler<DragEvent, T> | null | undefined;
	ondragleave?: __MimirSvelteEventHandler<DragEvent, T> | null | undefined;
	ontouchmove?: __MimirSvelteEventHandler<TouchEvent, T> | null | undefined;
	ontouchcancel?: __MimirSvelteEventHandler<TouchEvent, T> | null | undefined;
	onauxclick?: __MimirSvelteEventHandler<MouseEvent, T> | null | undefined;
	onmouseover?: __MimirSvelteEventHandler<MouseEvent, T> | null | undefined;
	onmouseout?: __MimirSvelteEventHandler<MouseEvent, T> | null | undefined;
	onplay?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	onpause?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	onended?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	ontimeupdate?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	onloadedmetadata?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	onloadeddata?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	onvolumechange?: __MimirSvelteEventHandler<Event, T> | null | undefined;
	onscrollend?: __MimirSvelteEventHandler<UIEvent, T> | null | undefined;
}

declare interface __MimirSvelteInputAttrs extends __MimirSvelteHTMLAttrs<HTMLInputElement> {
	value?: any;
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
	alt?: string | null | undefined;
	autocomplete?: string | null | undefined;
	pattern?: string | null | undefined;
	maxlength?: number | null | undefined;
	minlength?: number | null | undefined;
	size?: number | null | undefined;
	list?: string | null | undefined;
	form?: string | null | undefined;
	formaction?: string | null | undefined;
	formenctype?: string | null | undefined;
	formmethod?: string | null | undefined;
	formnovalidate?: boolean | null | undefined;
	formtarget?: string | null | undefined;
	group?: any;
	height?: number | string | null | undefined;
	width?: number | string | null | undefined;
	src?: string | null | undefined;
	webkitdirectory?: boolean | null | undefined;
	defaultValue?: any;
	defaultvalue?: any;
	defaultChecked?: boolean | null | undefined;
	defaultchecked?: boolean | null | undefined;
	capture?: boolean | "user" | "environment" | null | undefined;
	dirname?: string | null | undefined;
	popovertarget?: string | null | undefined;
	popovertargetaction?: "hide" | "show" | "toggle" | null | undefined;
}

declare interface __MimirSvelteTextareaAttrs extends __MimirSvelteHTMLAttrs<HTMLTextAreaElement> {
	value?: string | string[] | number | null | undefined;
	defaultValue?: string | string[] | number | null | undefined;
	defaultvalue?: string | string[] | number | null | undefined;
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
	form?: string | null | undefined;
	dirname?: string | null | undefined;
}

declare interface __MimirSvelteSelectAttrs extends __MimirSvelteHTMLAttrs<HTMLSelectElement> {
	value?: any;
	defaultValue?: any;
	defaultvalue?: any;
	disabled?: boolean | null | undefined;
	name?: string | null | undefined;
	required?: boolean | null | undefined;
	multiple?: boolean | null | undefined;
	size?: number | null | undefined;
	autocomplete?: string | null | undefined;
	form?: string | null | undefined;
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
	value?: string | string[] | number | null | undefined;
	form?: string | null | undefined;
	formaction?: string | null | undefined;
	formenctype?: string | null | undefined;
	formmethod?: string | null | undefined;
	formnovalidate?: boolean | null | undefined;
	formtarget?: string | null | undefined;
	popovertarget?: string | null | undefined;
	popovertargetaction?: "hide" | "show" | "toggle" | null | undefined;
	command?: string | null | undefined;
	commandfor?: string | null | undefined;
}

declare interface __MimirSvelteAnchorAttrs extends __MimirSvelteHTMLAttrs<HTMLAnchorElement> {
	href?: string | null | undefined;
	target?: string | null | undefined;
	rel?: string | null | undefined;
	download?: any;
	hreflang?: string | null | undefined;
	media?: string | null | undefined;
	ping?: string | null | undefined;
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
	fetchpriority?: "auto" | "high" | "low" | null | undefined;
	ismap?: boolean | null | undefined;
	usemap?: string | null | undefined;
	srcset?: string | null | undefined;
	sizes?: string | null | undefined;
	crossorigin?: string | null | undefined;
	referrerpolicy?: string | null | undefined;
}

declare interface __MimirSvelteFormAttrs extends __MimirSvelteHTMLAttrs<HTMLFormElement> {
	"accept-charset"?: string | null | undefined;
	action?: string | null | undefined;
	method?: string | null | undefined;
	name?: string | null | undefined;
	enctype?: string | null | undefined;
	novalidate?: boolean | null | undefined;
	target?: string | null | undefined;
	autocomplete?: string | null | undefined;
	rel?: string | null | undefined;
}

declare interface __MimirSvelteLabelAttrs extends __MimirSvelteHTMLAttrs<HTMLLabelElement> {
	for?: string | null | undefined;
}

declare interface __MimirSvelteDialogAttrs extends __MimirSvelteHTMLAttrs<HTMLDialogElement> {
	open?: boolean | null | undefined;
	closedby?: "any" | "closerequest" | "none" | null | undefined;
}

declare interface __MimirSvelteDetailsAttrs extends __MimirSvelteHTMLAttrs<HTMLDetailsElement> {
	open?: boolean | null | undefined;
	name?: string | null | undefined;
}

declare interface __MimirSvelteTdAttrs extends __MimirSvelteHTMLAttrs<HTMLTableCellElement> {
	align?: "left" | "center" | "right" | "justify" | "char" | null | undefined;
	colspan?: number | null | undefined;
	rowspan?: number | null | undefined;
	headers?: string | null | undefined;
	scope?: "col" | "colgroup" | "row" | "rowgroup" | null | undefined;
	abbr?: string | null | undefined;
	height?: number | string | null | undefined;
	width?: number | string | null | undefined;
	valign?: "top" | "middle" | "bottom" | "baseline" | null | undefined;
}

declare interface __MimirSvelteThAttrs extends __MimirSvelteHTMLAttrs<HTMLTableCellElement> {
	align?: "left" | "center" | "right" | "justify" | "char" | null | undefined;
	colspan?: number | null | undefined;
	rowspan?: number | null | undefined;
	headers?: string | null | undefined;
	scope?: "col" | "colgroup" | "row" | "rowgroup" | null | undefined;
	abbr?: string | null | undefined;
	height?: number | string | null | undefined;
	width?: number | string | null | undefined;
	valign?: "top" | "middle" | "bottom" | "baseline" | null | undefined;
}

declare interface __MimirSvelteColAttrs extends __MimirSvelteHTMLAttrs<HTMLTableColElement> {
	span?: number | null | undefined;
	width?: number | string | null | undefined;
}

declare interface __MimirSvelteFieldsetAttrs extends __MimirSvelteHTMLAttrs<HTMLFieldSetElement> {
	disabled?: boolean | null | undefined;
	form?: string | null | undefined;
	name?: string | null | undefined;
}

declare interface __MimirSvelteOlAttrs extends __MimirSvelteHTMLAttrs<HTMLOListElement> {
	reversed?: boolean | null | undefined;
	start?: number | null | undefined;
	type?: "1" | "a" | "A" | "i" | "I" | null | undefined;
}

declare interface __MimirSvelteLiAttrs extends __MimirSvelteHTMLAttrs<HTMLLIElement> {
	value?: string | string[] | number | null | undefined;
}

declare interface __MimirSvelteProgressAttrs extends __MimirSvelteHTMLAttrs<HTMLProgressElement> {
	max?: number | string | null | undefined;
	value?: string | string[] | number | null | undefined;
}

declare interface __MimirSvelteMeterAttrs extends __MimirSvelteHTMLAttrs<HTMLMeterElement> {
	form?: string | null | undefined;
	high?: number | null | undefined;
	low?: number | null | undefined;
	max?: number | string | null | undefined;
	min?: number | string | null | undefined;
	optimum?: number | null | undefined;
	value?: string | string[] | number | null | undefined;
}

declare interface __MimirSvelteTimeAttrs extends __MimirSvelteHTMLAttrs<HTMLTimeElement> {
	datetime?: string | null | undefined;
}

declare interface __MimirSvelteOutputAttrs extends __MimirSvelteHTMLAttrs<HTMLOutputElement> {
	for?: string | null | undefined;
	form?: string | null | undefined;
	name?: string | null | undefined;
}

declare interface __MimirSvelteOptgroupAttrs extends __MimirSvelteHTMLAttrs<HTMLOptGroupElement> {
	disabled?: boolean | null | undefined;
	label?: string | null | undefined;
}

declare interface __MimirSvelteSourceAttrs extends __MimirSvelteHTMLAttrs<HTMLSourceElement> {
	media?: string | null | undefined;
	sizes?: string | null | undefined;
	src?: string | null | undefined;
	srcset?: string | null | undefined;
	type?: string | null | undefined;
	width?: number | string | null | undefined;
	height?: number | string | null | undefined;
}

declare interface __MimirSvelteTrackAttrs extends __MimirSvelteHTMLAttrs<HTMLTrackElement> {
	default?: boolean | null | undefined;
	kind?: "captions" | "chapters" | "descriptions" | "metadata" | "subtitles" | null | undefined;
	label?: string | null | undefined;
	src?: string | null | undefined;
	srclang?: string | null | undefined;
}

declare interface __MimirSvelteAreaAttrs extends __MimirSvelteHTMLAttrs<HTMLAreaElement> {
	alt?: string | null | undefined;
	coords?: string | null | undefined;
	download?: any;
	href?: string | null | undefined;
	hreflang?: string | null | undefined;
	media?: string | null | undefined;
	ping?: string | null | undefined;
	referrerpolicy?: string | null | undefined;
	rel?: string | null | undefined;
	shape?: string | null | undefined;
	target?: string | null | undefined;
}

declare interface __MimirSvelteBaseAttrs extends __MimirSvelteHTMLAttrs<HTMLBaseElement> {
	href?: string | null | undefined;
	target?: string | null | undefined;
}

declare interface __MimirSvelteDataAttrs extends __MimirSvelteHTMLAttrs<HTMLDataElement> {
	value?: string | string[] | number | null | undefined;
}

declare interface __MimirSvelteEmbedAttrs extends __MimirSvelteHTMLAttrs<HTMLEmbedElement> {
	height?: number | string | null | undefined;
	src?: string | null | undefined;
	type?: string | null | undefined;
	width?: number | string | null | undefined;
}

declare interface __MimirSvelteLinkAttrs extends __MimirSvelteHTMLAttrs<HTMLLinkElement> {
	as?: string | null | undefined;
	blocking?: string | null | undefined;
	crossorigin?: "anonymous" | "use-credentials" | "" | null | undefined;
	disabled?: boolean | null | undefined;
	fetchpriority?: "high" | "low" | "auto" | null | undefined;
	href?: string | null | undefined;
	hreflang?: string | null | undefined;
	imagesizes?: string | null | undefined;
	imagesrcset?: string | null | undefined;
	integrity?: string | null | undefined;
	media?: string | null | undefined;
	referrerpolicy?: string | null | undefined;
	rel?: string | null | undefined;
	sizes?: string | null | undefined;
	type?: string | null | undefined;
}

declare interface __MimirSvelteMapAttrs extends __MimirSvelteHTMLAttrs<HTMLMapElement> {
	name?: string | null | undefined;
}

declare interface __MimirSvelteMetaAttrs extends __MimirSvelteHTMLAttrs<HTMLMetaElement> {
	charset?: string | null | undefined;
	content?: string | null | undefined;
	"http-equiv"?: string | null | undefined;
	media?: string | null | undefined;
	name?: string | null | undefined;
	property?: string | null | undefined;
}

declare interface __MimirSvelteObjectAttrs extends __MimirSvelteHTMLAttrs<HTMLObjectElement> {
	data?: string | null | undefined;
	form?: string | null | undefined;
	height?: number | string | null | undefined;
	name?: string | null | undefined;
	type?: string | null | undefined;
	usemap?: string | null | undefined;
	width?: number | string | null | undefined;
}

declare interface __MimirSvelteParamAttrs extends __MimirSvelteHTMLAttrs<HTMLParamElement> {
	name?: string | null | undefined;
	value?: string | string[] | number | null | undefined;
}

declare interface __MimirSvelteSlotAttrs extends __MimirSvelteHTMLAttrs<HTMLSlotElement> {
	name?: string | null | undefined;
}

declare interface __MimirSvelteMathMLAttrs<T extends EventTarget = MathMLElement> extends __MimirSvelteHTMLAttrs<T> {
	display?: "block" | "inline" | null | undefined;
	displaystyle?: boolean | "true" | "false" | null | undefined;
	mathbackground?: string | null | undefined;
	mathcolor?: string | null | undefined;
	mathsize?: string | null | undefined;
	mathvariant?: string | null | undefined;
	scriptlevel?: number | string | null | undefined;
	lspace?: number | string | null | undefined;
	rspace?: number | string | null | undefined;
	stretchy?: boolean | "true" | "false" | null | undefined;
	symmetric?: boolean | "true" | "false" | null | undefined;
	maxsize?: number | string | null | undefined;
	minsize?: number | string | null | undefined;
	largeop?: boolean | "true" | "false" | null | undefined;
	movablelimits?: boolean | "true" | "false" | null | undefined;
	accent?: boolean | "true" | "false" | null | undefined;
	accentunder?: boolean | "true" | "false" | null | undefined;
	fence?: boolean | "true" | "false" | null | undefined;
	separator?: boolean | "true" | "false" | null | undefined;
	linethickness?: number | string | null | undefined;
	columnalign?: string | null | undefined;
	rowalign?: string | null | undefined;
	columnspacing?: string | null | undefined;
	rowspacing?: string | null | undefined;
	columnlines?: string | null | undefined;
	rowlines?: string | null | undefined;
	frame?: string | null | undefined;
	framespacing?: string | null | undefined;
	equalrows?: boolean | "true" | "false" | null | undefined;
	equalcolumns?: boolean | "true" | "false" | null | undefined;
	columnspan?: number | string | null | undefined;
	rowspan?: number | string | null | undefined;
	width?: number | string | null | undefined;
	height?: number | string | null | undefined;
	depth?: number | string | null | undefined;
	voffset?: number | string | null | undefined;
	encoding?: string | null | undefined;
	src?: string | null | undefined;
	href?: string | null | undefined;
	alttext?: string | null | undefined;
	form?: "prefix" | "infix" | "postfix" | null | undefined;
	open?: string | null | undefined;
	close?: string | null | undefined;
	separators?: string | null | undefined;
	notation?: string | null | undefined;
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
	// Root, namespace, linking & conditional processing
	xmlns?: string | null | undefined;
	"xmlns:xlink"?: string | null | undefined;
	"xml:base"?: string | null | undefined;
	"xml:lang"?: string | null | undefined;
	"xml:space"?: string | null | undefined;
	version?: number | string | null | undefined;
	baseProfile?: number | string | null | undefined;
	viewBox?: string | null | undefined;
	preserveAspectRatio?: string | null | undefined;
	zoomAndPan?: string | null | undefined;
	contentScriptType?: number | string | null | undefined;
	contentStyleType?: number | string | null | undefined;
	externalResourcesRequired?: boolean | number | string | null | undefined;
	requiredExtensions?: number | string | null | undefined;
	requiredFeatures?: number | string | null | undefined;
	systemLanguage?: number | string | null | undefined;
	focusable?: boolean | number | string | null | undefined;
	href?: string | null | undefined;
	"xlink:actuate"?: string | null | undefined;
	"xlink:arcrole"?: string | null | undefined;
	"xlink:href"?: string | null | undefined;
	"xlink:role"?: string | null | undefined;
	"xlink:show"?: string | null | undefined;
	"xlink:title"?: string | null | undefined;
	"xlink:type"?: string | null | undefined;
	target?: string | null | undefined;
	crossorigin?: "anonymous" | "use-credentials" | "" | null | undefined;
	decoding?: "async" | "auto" | "sync" | null | undefined;
	fetchpriority?: "high" | "low" | "auto" | null | undefined;
	media?: string | null | undefined;
	type?: string | null | undefined;
	name?: string | null | undefined;
	value?: number | string | null | undefined;

	// Geometry, coordinates & dimensions
	x?: number | string | null | undefined;
	y?: number | string | null | undefined;
	x1?: number | string | null | undefined;
	y1?: number | string | null | undefined;
	x2?: number | string | null | undefined;
	y2?: number | string | null | undefined;
	cx?: number | string | null | undefined;
	cy?: number | string | null | undefined;
	r?: number | string | null | undefined;
	rx?: number | string | null | undefined;
	ry?: number | string | null | undefined;
	fx?: number | string | null | undefined;
	fy?: number | string | null | undefined;
	fr?: number | string | null | undefined;
	dx?: number | string | null | undefined;
	dy?: number | string | null | undefined;
	width?: number | string | null | undefined;
	height?: number | string | null | undefined;
	d?: string | null | undefined;
	points?: string | null | undefined;
	pathLength?: number | string | null | undefined;
	rotate?: number | string | null | undefined;
	startOffset?: number | string | null | undefined;
	textLength?: number | string | null | undefined;
	lengthAdjust?: number | string | null | undefined;
	method?: string | null | undefined;
	spacing?: number | string | null | undefined;
	side?: string | null | undefined;
	viewTarget?: number | string | null | undefined;

	// Presentation: fill, stroke, paint, color & opacity
	color?: string | null | undefined;
	"color-interpolation"?: number | string | null | undefined;
	"color-interpolation-filters"?: "auto" | "sRGB" | "linearRGB" | "inherit" | null | undefined;
	"color-profile"?: number | string | null | undefined;
	"color-rendering"?: number | string | null | undefined;
	fill?: string | null | undefined;
	"fill-opacity"?: number | string | null | undefined;
	"fill-rule"?: "nonzero" | "evenodd" | "inherit" | null | undefined;
	stroke?: string | null | undefined;
	"stroke-dasharray"?: number | string | null | undefined;
	"stroke-dashoffset"?: number | string | null | undefined;
	"stroke-linecap"?: "butt" | "round" | "square" | "inherit" | null | undefined;
	"stroke-linejoin"?: "miter" | "round" | "bevel" | "arcs" | "miter-clip" | "inherit" | null | undefined;
	"stroke-miterlimit"?: number | string | null | undefined;
	"stroke-opacity"?: number | string | null | undefined;
	"stroke-width"?: number | string | null | undefined;
	opacity?: number | string | null | undefined;
	"paint-order"?: number | string | null | undefined;
	"vector-effect"?: number | string | null | undefined;
	"solid-color"?: string | null | undefined;
	"solid-opacity"?: number | string | null | undefined;
	"stop-color"?: string | null | undefined;
	"stop-opacity"?: number | string | null | undefined;
	"flood-color"?: number | string | null | undefined;
	"flood-opacity"?: number | string | null | undefined;
	"lighting-color"?: number | string | null | undefined;

	// Transform, clip, mask, filter, rendering & interaction
	transform?: string | null | undefined;
	"transform-origin"?: string | null | undefined;
	clip?: number | string | null | undefined;
	"clip-path"?: string | null | undefined;
	"clip-rule"?: number | string | null | undefined;
	mask?: string | null | undefined;
	"mask-type"?: string | null | undefined;
	filter?: string | null | undefined;
	cursor?: number | string | null | undefined;
	display?: number | string | null | undefined;
	visibility?: number | string | null | undefined;
	overflow?: number | string | null | undefined;
	"pointer-events"?: number | string | null | undefined;
	"image-rendering"?: number | string | null | undefined;
	"shape-rendering"?: number | string | null | undefined;
	"text-rendering"?: number | string | null | undefined;
	"buffered-rendering"?: number | string | null | undefined;
	"enable-background"?: number | string | null | undefined;
	"rendering-intent"?: number | string | null | undefined;
	direction?: number | string | null | undefined;
	"unicode-bidi"?: number | string | null | undefined;
	"writing-mode"?: number | string | null | undefined;

	// Typography & text layout
	"alignment-baseline"?:
		| "auto"
		| "baseline"
		| "before-edge"
		| "text-before-edge"
		| "middle"
		| "central"
		| "after-edge"
		| "text-after-edge"
		| "ideographic"
		| "alphabetic"
		| "hanging"
		| "mathematical"
		| "inherit"
		| null
		| undefined;
	"baseline-shift"?: number | string | null | undefined;
	"dominant-baseline"?: number | string | null | undefined;
	"font-family"?: string | null | undefined;
	"font-size"?: number | string | null | undefined;
	"font-size-adjust"?: number | string | null | undefined;
	"font-stretch"?: number | string | null | undefined;
	"font-style"?: number | string | null | undefined;
	"font-variant"?: number | string | null | undefined;
	"font-weight"?: number | string | null | undefined;
	"glyph-orientation-horizontal"?: number | string | null | undefined;
	"glyph-orientation-vertical"?: number | string | null | undefined;
	kerning?: number | string | null | undefined;
	"letter-spacing"?: number | string | null | undefined;
	"text-anchor"?: string | null | undefined;
	"text-decoration"?: number | string | null | undefined;
	"word-spacing"?: number | string | null | undefined;

	// Gradients, patterns, markers, clipPath & mask units
	offset?: number | string | null | undefined;
	gradientUnits?: string | null | undefined;
	gradientTransform?: string | null | undefined;
	spreadMethod?: string | null | undefined;
	patternUnits?: string | null | undefined;
	patternContentUnits?: string | null | undefined;
	patternTransform?: number | string | null | undefined;
	clipPathUnits?: number | string | null | undefined;
	maskUnits?: number | string | null | undefined;
	maskContentUnits?: number | string | null | undefined;
	filterUnits?: number | string | null | undefined;
	primitiveUnits?: number | string | null | undefined;
	markerUnits?: number | string | null | undefined;
	markerWidth?: number | string | null | undefined;
	markerHeight?: number | string | null | undefined;
	refX?: number | string | null | undefined;
	refY?: number | string | null | undefined;
	orient?: number | string | null | undefined;
	"marker-start"?: string | null | undefined;
	"marker-mid"?: string | null | undefined;
	"marker-end"?: string | null | undefined;

	// Filter primitives (<fe*>)
	in?: string | null | undefined;
	in2?: number | string | null | undefined;
	result?: string | null | undefined;
	mode?: number | string | null | undefined;
	operator?: number | string | null | undefined;
	values?: string | null | undefined;
	stdDeviation?: number | string | null | undefined;
	edgeMode?: number | string | null | undefined;
	baseFrequency?: number | string | null | undefined;
	numOctaves?: number | string | null | undefined;
	seed?: number | string | null | undefined;
	stitchTiles?: number | string | null | undefined;
	radius?: number | string | null | undefined;
	scale?: number | string | null | undefined;
	xChannelSelector?: string | null | undefined;
	yChannelSelector?: string | null | undefined;
	surfaceScale?: number | string | null | undefined;
	diffuseConstant?: number | string | null | undefined;
	specularConstant?: number | string | null | undefined;
	specularExponent?: number | string | null | undefined;
	kernelMatrix?: number | string | null | undefined;
	kernelUnitLength?: number | string | null | undefined;
	order?: number | string | null | undefined;
	divisor?: number | string | null | undefined;
	bias?: number | string | null | undefined;
	targetX?: number | string | null | undefined;
	targetY?: number | string | null | undefined;
	preserveAlpha?: boolean | number | string | null | undefined;
	k1?: number | string | null | undefined;
	k2?: number | string | null | undefined;
	k3?: number | string | null | undefined;
	k4?: number | string | null | undefined;
	tableValues?: number | string | null | undefined;
	slope?: number | string | null | undefined;
	intercept?: number | string | null | undefined;
	amplitude?: number | string | null | undefined;
	exponent?: number | string | null | undefined;
	azimuth?: number | string | null | undefined;
	elevation?: number | string | null | undefined;
	pointsAtX?: number | string | null | undefined;
	pointsAtY?: number | string | null | undefined;
	pointsAtZ?: number | string | null | undefined;
	limitingConeAngle?: number | string | null | undefined;
	z?: number | string | null | undefined;
	filterRes?: number | string | null | undefined;

	// SMIL animation (<animate>, <animateMotion>, <animateTransform>, <set>)
	accumulate?: "none" | "sum" | null | undefined;
	additive?: "replace" | "sum" | null | undefined;
	attributeName?: string | null | undefined;
	attributeType?: string | null | undefined;
	begin?: number | string | null | undefined;
	by?: number | string | null | undefined;
	calcMode?: number | string | null | undefined;
	dur?: number | string | null | undefined;
	end?: number | string | null | undefined;
	from?: number | string | null | undefined;
	to?: number | string | null | undefined;
	keyPoints?: number | string | null | undefined;
	keySplines?: number | string | null | undefined;
	keyTimes?: number | string | null | undefined;
	max?: number | string | null | undefined;
	min?: number | string | null | undefined;
	origin?: number | string | null | undefined;
	path?: string | null | undefined;
	repeatCount?: number | string | null | undefined;
	repeatDur?: number | string | null | undefined;
	restart?: number | string | null | undefined;
	autoReverse?: boolean | number | string | null | undefined;
	accelerate?: number | string | null | undefined;
	decelerate?: number | string | null | undefined;
	speed?: number | string | null | undefined;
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
	abbr: __MimirSvelteHTMLAttrs<HTMLElement>;
	address: __MimirSvelteHTMLAttrs<HTMLElement>;
	area: __MimirSvelteAreaAttrs;
	article: __MimirSvelteHTMLAttrs<HTMLElement>;
	aside: __MimirSvelteHTMLAttrs<HTMLElement>;
	audio: __MimirSvelteAudioAttrs;
	b: __MimirSvelteHTMLAttrs<HTMLElement>;
	base: __MimirSvelteBaseAttrs;
	bdi: __MimirSvelteHTMLAttrs<HTMLElement>;
	bdo: __MimirSvelteHTMLAttrs<HTMLElement>;
	blockquote: __MimirSvelteHTMLAttrs<HTMLElement> & { cite?: string | null | undefined };
	body: __MimirSvelteHTMLAttrs<HTMLBodyElement>;
	br: __MimirSvelteHTMLAttrs<HTMLElement>;
	button: __MimirSvelteButtonAttrs;
	canvas: __MimirSvelteCanvasAttrs;
	caption: __MimirSvelteHTMLAttrs<HTMLElement>;
	cite: __MimirSvelteHTMLAttrs<HTMLElement>;
	code: __MimirSvelteHTMLAttrs<HTMLElement>;
	col: __MimirSvelteColAttrs;
	colgroup: __MimirSvelteColAttrs;
	data: __MimirSvelteDataAttrs;
	datalist: __MimirSvelteHTMLAttrs<HTMLElement>;
	dd: __MimirSvelteHTMLAttrs<HTMLElement>;
	del: __MimirSvelteHTMLAttrs<HTMLElement> & { cite?: string | null | undefined; datetime?: string | null | undefined };
	details: __MimirSvelteDetailsAttrs;
	dfn: __MimirSvelteHTMLAttrs<HTMLElement>;
	dialog: __MimirSvelteDialogAttrs;
	div: __MimirSvelteHTMLAttrs<HTMLDivElement>;
	dl: __MimirSvelteHTMLAttrs<HTMLElement>;
	dt: __MimirSvelteHTMLAttrs<HTMLElement>;
	em: __MimirSvelteHTMLAttrs<HTMLElement>;
	embed: __MimirSvelteEmbedAttrs;
	fieldset: __MimirSvelteFieldsetAttrs;
	figcaption: __MimirSvelteHTMLAttrs<HTMLElement>;
	figure: __MimirSvelteHTMLAttrs<HTMLElement>;
	footer: __MimirSvelteHTMLAttrs<HTMLElement>;
	form: __MimirSvelteFormAttrs;
	h1: __MimirSvelteHTMLAttrs<HTMLHeadingElement>;
	h2: __MimirSvelteHTMLAttrs<HTMLHeadingElement>;
	h3: __MimirSvelteHTMLAttrs<HTMLHeadingElement>;
	h4: __MimirSvelteHTMLAttrs<HTMLHeadingElement>;
	h5: __MimirSvelteHTMLAttrs<HTMLHeadingElement>;
	h6: __MimirSvelteHTMLAttrs<HTMLHeadingElement>;
	head: __MimirSvelteHTMLAttrs<HTMLHeadElement>;
	header: __MimirSvelteHTMLAttrs<HTMLElement>;
	hgroup: __MimirSvelteHTMLAttrs<HTMLElement>;
	hr: __MimirSvelteHTMLAttrs<HTMLElement>;
	html: __MimirSvelteHTMLAttrs<HTMLHtmlElement>;
	i: __MimirSvelteHTMLAttrs<HTMLElement>;
	iframe: __MimirSvelteHTMLAttrs<HTMLIFrameElement> & {
		allow?: string | null | undefined;
		allowfullscreen?: boolean | null | undefined;
		loading?: "eager" | "lazy" | null | undefined;
		name?: string | null | undefined;
		referrerpolicy?: string | null | undefined;
		sandbox?: string | null | undefined;
		src?: string | null | undefined;
		srcdoc?: string | null | undefined;
		width?: number | string | null | undefined;
		height?: number | string | null | undefined;
	};
	img: __MimirSvelteImgAttrs;
	input: __MimirSvelteInputAttrs;
	ins: __MimirSvelteHTMLAttrs<HTMLElement> & { cite?: string | null | undefined; datetime?: string | null | undefined };
	kbd: __MimirSvelteHTMLAttrs<HTMLElement>;
	label: __MimirSvelteLabelAttrs;
	legend: __MimirSvelteHTMLAttrs<HTMLElement>;
	li: __MimirSvelteLiAttrs;
	link: __MimirSvelteLinkAttrs;
	main: __MimirSvelteHTMLAttrs<HTMLElement>;
	map: __MimirSvelteMapAttrs;
	mark: __MimirSvelteHTMLAttrs<HTMLElement>;
	menu: __MimirSvelteHTMLAttrs<HTMLElement>;
	meta: __MimirSvelteMetaAttrs;
	meter: __MimirSvelteMeterAttrs;
	nav: __MimirSvelteHTMLAttrs<HTMLElement>;
	noscript: __MimirSvelteHTMLAttrs<HTMLElement>;
	object: __MimirSvelteObjectAttrs;
	ol: __MimirSvelteOlAttrs;
	optgroup: __MimirSvelteOptgroupAttrs;
	option: __MimirSvelteOptionAttrs;
	output: __MimirSvelteOutputAttrs;
	p: __MimirSvelteHTMLAttrs<HTMLParagraphElement>;
	param: __MimirSvelteParamAttrs;
	picture: __MimirSvelteHTMLAttrs<HTMLElement>;
	pre: __MimirSvelteHTMLAttrs<HTMLElement>;
	progress: __MimirSvelteProgressAttrs;
	q: __MimirSvelteHTMLAttrs<HTMLElement> & { cite?: string | null | undefined };
	rp: __MimirSvelteHTMLAttrs<HTMLElement>;
	rt: __MimirSvelteHTMLAttrs<HTMLElement>;
	ruby: __MimirSvelteHTMLAttrs<HTMLElement>;
	s: __MimirSvelteHTMLAttrs<HTMLElement>;
	samp: __MimirSvelteHTMLAttrs<HTMLElement>;
	search: __MimirSvelteHTMLAttrs<HTMLElement>;
	section: __MimirSvelteHTMLAttrs<HTMLElement>;
	select: __MimirSvelteSelectAttrs;
	selectedcontent: __MimirSvelteHTMLAttrs<HTMLElement>;
	slot: __MimirSvelteSlotAttrs;
	small: __MimirSvelteHTMLAttrs<HTMLElement>;
	source: __MimirSvelteSourceAttrs;
	span: __MimirSvelteHTMLAttrs<HTMLSpanElement>;
	strong: __MimirSvelteHTMLAttrs<HTMLElement>;
	sub: __MimirSvelteHTMLAttrs<HTMLElement>;
	summary: __MimirSvelteHTMLAttrs<HTMLElement>;
	sup: __MimirSvelteHTMLAttrs<HTMLElement>;
	table: __MimirSvelteHTMLAttrs<HTMLTableElement>;
	tbody: __MimirSvelteHTMLAttrs<HTMLTableSectionElement>;
	td: __MimirSvelteTdAttrs;
	template: __MimirSvelteHTMLAttrs<HTMLElement>;
	textarea: __MimirSvelteTextareaAttrs;
	tfoot: __MimirSvelteHTMLAttrs<HTMLTableSectionElement>;
	th: __MimirSvelteThAttrs;
	thead: __MimirSvelteHTMLAttrs<HTMLTableSectionElement>;
	time: __MimirSvelteTimeAttrs;
	title: __MimirSvelteHTMLAttrs<HTMLElement>;
	tr: __MimirSvelteHTMLAttrs<HTMLTableRowElement>;
	track: __MimirSvelteTrackAttrs;
	u: __MimirSvelteHTMLAttrs<HTMLElement>;
	ul: __MimirSvelteHTMLAttrs<HTMLUListElement>;
	var: __MimirSvelteHTMLAttrs<HTMLElement>;
	video: __MimirSvelteVideoAttrs;
	wbr: __MimirSvelteHTMLAttrs<HTMLElement>;
	// SVG elements
	svg: __MimirSvelteSVGAttrs<SVGSVGElement>;
	g: __MimirSvelteSVGAttrs<SVGGElement>;
	defs: __MimirSvelteSVGAttrs<SVGDefsElement>;
	symbol: __MimirSvelteSVGAttrs<SVGSymbolElement>;
	use: __MimirSvelteSVGAttrs<SVGUseElement>;
	path: __MimirSvelteSVGAttrs<SVGPathElement>;
	line: __MimirSvelteSVGAttrs<SVGLineElement>;
	rect: __MimirSvelteSVGAttrs<SVGRectElement>;
	circle: __MimirSvelteSVGAttrs<SVGCircleElement>;
	ellipse: __MimirSvelteSVGAttrs<SVGEllipseElement>;
	polygon: __MimirSvelteSVGAttrs<SVGPolygonElement>;
	polyline: __MimirSvelteSVGAttrs<SVGPolylineElement>;
	text: __MimirSvelteSVGAttrs<SVGTextElement>;
	tspan: __MimirSvelteSVGAttrs<SVGTSpanElement>;
	textPath: __MimirSvelteSVGAttrs<SVGTextPathElement>;
	image: __MimirSvelteSVGAttrs<SVGImageElement>;
	foreignObject: __MimirSvelteSVGAttrs<SVGForeignObjectElement>;
	clipPath: __MimirSvelteSVGAttrs<SVGClipPathElement>;
	mask: __MimirSvelteSVGAttrs<SVGMaskElement>;
	pattern: __MimirSvelteSVGAttrs<SVGPatternElement>;
	marker: __MimirSvelteSVGAttrs<SVGMarkerElement>;
	linearGradient: __MimirSvelteSVGAttrs<SVGLinearGradientElement>;
	radialGradient: __MimirSvelteSVGAttrs<SVGRadialGradientElement>;
	stop: __MimirSvelteSVGAttrs<SVGStopElement>;
	filter: __MimirSvelteSVGAttrs<SVGFilterElement>;
	feBlend: __MimirSvelteSVGAttrs<SVGFEBlendElement>;
	feColorMatrix: __MimirSvelteSVGAttrs<SVGFEColorMatrixElement>;
	feComponentTransfer: __MimirSvelteSVGAttrs<SVGFEComponentTransferElement>;
	feComposite: __MimirSvelteSVGAttrs<SVGFECompositeElement>;
	feConvolveMatrix: __MimirSvelteSVGAttrs<SVGFEConvolveMatrixElement>;
	feDiffuseLighting: __MimirSvelteSVGAttrs<SVGFEDiffuseLightingElement>;
	feDisplacementMap: __MimirSvelteSVGAttrs<SVGFEDisplacementMapElement>;
	feDistantLight: __MimirSvelteSVGAttrs<SVGFEDistantLightElement>;
	feDropShadow: __MimirSvelteSVGAttrs<SVGFEDropShadowElement>;
	feFlood: __MimirSvelteSVGAttrs<SVGFEFloodElement>;
	feFuncA: __MimirSvelteSVGAttrs<SVGFEFuncAElement>;
	feFuncB: __MimirSvelteSVGAttrs<SVGFEFuncBElement>;
	feFuncG: __MimirSvelteSVGAttrs<SVGFEFuncGElement>;
	feFuncR: __MimirSvelteSVGAttrs<SVGFEFuncRElement>;
	feGaussianBlur: __MimirSvelteSVGAttrs<SVGFEGaussianBlurElement>;
	feImage: __MimirSvelteSVGAttrs<SVGFEImageElement>;
	feMerge: __MimirSvelteSVGAttrs<SVGFEMergeElement>;
	feMergeNode: __MimirSvelteSVGAttrs<SVGFEMergeNodeElement>;
	feMorphology: __MimirSvelteSVGAttrs<SVGFEMorphologyElement>;
	feOffset: __MimirSvelteSVGAttrs<SVGFEOffsetElement>;
	fePointLight: __MimirSvelteSVGAttrs<SVGFEPointLightElement>;
	feSpecularLighting: __MimirSvelteSVGAttrs<SVGFESpecularLightingElement>;
	feSpotLight: __MimirSvelteSVGAttrs<SVGFESpotLightElement>;
	feTile: __MimirSvelteSVGAttrs<SVGFETileElement>;
	feTurbulence: __MimirSvelteSVGAttrs<SVGFETurbulenceElement>;
	desc: __MimirSvelteSVGAttrs<SVGDescElement>;
	metadata: __MimirSvelteSVGAttrs<SVGMetadataElement>;
	animate: __MimirSvelteSVGAttrs<SVGAnimateElement>;
	animateMotion: __MimirSvelteSVGAttrs<SVGAnimateMotionElement>;
	animateTransform: __MimirSvelteSVGAttrs<SVGAnimateTransformElement>;
	mpath: __MimirSvelteSVGAttrs<SVGMPathElement>;
	set: __MimirSvelteSVGAttrs<SVGSetElement>;
	switch: __MimirSvelteSVGAttrs<SVGSwitchElement>;
	view: __MimirSvelteSVGAttrs<SVGViewElement>;
	discard: __MimirSvelteSVGAttrs<SVGElement>;
	// MathML elements
	math: __MimirSvelteMathMLAttrs;
	mrow: __MimirSvelteMathMLAttrs;
	mi: __MimirSvelteMathMLAttrs;
	mn: __MimirSvelteMathMLAttrs;
	mo: __MimirSvelteMathMLAttrs;
	mfrac: __MimirSvelteMathMLAttrs;
	msup: __MimirSvelteMathMLAttrs;
	msub: __MimirSvelteMathMLAttrs;
	msubsup: __MimirSvelteMathMLAttrs;
	msqrt: __MimirSvelteMathMLAttrs;
	mroot: __MimirSvelteMathMLAttrs;
	mtext: __MimirSvelteMathMLAttrs;
	mtable: __MimirSvelteMathMLAttrs;
	mtr: __MimirSvelteMathMLAttrs;
	mtd: __MimirSvelteMathMLAttrs;
	mspace: __MimirSvelteMathMLAttrs;
	mstyle: __MimirSvelteMathMLAttrs;
	mover: __MimirSvelteMathMLAttrs;
	munder: __MimirSvelteMathMLAttrs;
	munderover: __MimirSvelteMathMLAttrs;
	semantics: __MimirSvelteMathMLAttrs;
	annotation: __MimirSvelteMathMLAttrs;
	"annotation-xml": __MimirSvelteMathMLAttrs;
	mpadded: __MimirSvelteMathMLAttrs;
	mphantom: __MimirSvelteMathMLAttrs;
	ms: __MimirSvelteMathMLAttrs;
	merror: __MimirSvelteMathMLAttrs;
	mmultiscripts: __MimirSvelteMathMLAttrs;
	mprescripts: __MimirSvelteMathMLAttrs;
	none: __MimirSvelteMathMLAttrs;
	"svelte:window": __MimirSvelteWindowAttrs;
	"svelte:document": __MimirSvelteDocumentAttrs;
	"svelte:body": __MimirSvelteHTMLAttrs<HTMLElement>;
	"svelte:head": __MimirSvelteHTMLAttrs<HTMLElement>;
	"svelte:boundary": __MimirSvelteBoundaryAttrs;
}

declare interface __MimirSvelteElementInstance {
	a: HTMLAnchorElement;
	area: HTMLAreaElement;
	audio: HTMLAudioElement;
	base: HTMLBaseElement;
	body: HTMLBodyElement;
	button: HTMLButtonElement;
	canvas: HTMLCanvasElement;
	col: HTMLTableColElement;
	colgroup: HTMLTableColElement;
	data: HTMLDataElement;
	details: HTMLDetailsElement;
	dialog: HTMLDialogElement;
	div: HTMLDivElement;
	embed: HTMLEmbedElement;
	fieldset: HTMLFieldSetElement;
	form: HTMLFormElement;
	h1: HTMLHeadingElement;
	h2: HTMLHeadingElement;
	h3: HTMLHeadingElement;
	h4: HTMLHeadingElement;
	h5: HTMLHeadingElement;
	h6: HTMLHeadingElement;
	head: HTMLHeadElement;
	html: HTMLHtmlElement;
	iframe: HTMLIFrameElement;
	img: HTMLImageElement;
	input: HTMLInputElement;
	label: HTMLLabelElement;
	li: HTMLLIElement;
	link: HTMLLinkElement;
	map: HTMLMapElement;
	meta: HTMLMetaElement;
	meter: HTMLMeterElement;
	object: HTMLObjectElement;
	ol: HTMLOListElement;
	optgroup: HTMLOptGroupElement;
	option: HTMLOptionElement;
	output: HTMLOutputElement;
	p: HTMLParagraphElement;
	param: HTMLParamElement;
	progress: HTMLProgressElement;
	select: HTMLSelectElement;
	slot: HTMLSlotElement;
	source: HTMLSourceElement;
	span: HTMLSpanElement;
	table: HTMLTableElement;
	tbody: HTMLTableSectionElement;
	td: HTMLTableCellElement;
	textarea: HTMLTextAreaElement;
	tfoot: HTMLTableSectionElement;
	th: HTMLTableCellElement;
	thead: HTMLTableSectionElement;
	time: HTMLTimeElement;
	tr: HTMLTableRowElement;
	track: HTMLTrackElement;
	ul: HTMLUListElement;
	video: HTMLVideoElement;
	svg: SVGSVGElement;
	g: SVGGElement;
	defs: SVGDefsElement;
	symbol: SVGSymbolElement;
	use: SVGUseElement;
	path: SVGPathElement;
	line: SVGLineElement;
	rect: SVGRectElement;
	circle: SVGCircleElement;
	ellipse: SVGEllipseElement;
	polygon: SVGPolygonElement;
	polyline: SVGPolylineElement;
	text: SVGTextElement;
	tspan: SVGTSpanElement;
	textPath: SVGTextPathElement;
	image: SVGImageElement;
	foreignObject: SVGForeignObjectElement;
	clipPath: SVGClipPathElement;
	mask: SVGMaskElement;
	pattern: SVGPatternElement;
	marker: SVGMarkerElement;
	linearGradient: SVGLinearGradientElement;
	radialGradient: SVGRadialGradientElement;
	stop: SVGStopElement;
	filter: SVGFilterElement;
	feBlend: SVGFEBlendElement;
	feColorMatrix: SVGFEColorMatrixElement;
	feComponentTransfer: SVGFEComponentTransferElement;
	feComposite: SVGFECompositeElement;
	feConvolveMatrix: SVGFEConvolveMatrixElement;
	feDiffuseLighting: SVGFEDiffuseLightingElement;
	feDisplacementMap: SVGFEDisplacementMapElement;
	feDistantLight: SVGFEDistantLightElement;
	feDropShadow: SVGFEDropShadowElement;
	feFlood: SVGFEFloodElement;
	feFuncA: SVGFEFuncAElement;
	feFuncB: SVGFEFuncBElement;
	feFuncG: SVGFEFuncGElement;
	feFuncR: SVGFEFuncRElement;
	feGaussianBlur: SVGFEGaussianBlurElement;
	feImage: SVGFEImageElement;
	feMerge: SVGFEMergeElement;
	feMergeNode: SVGFEMergeNodeElement;
	feMorphology: SVGFEMorphologyElement;
	feOffset: SVGFEOffsetElement;
	fePointLight: SVGFEPointLightElement;
	feSpecularLighting: SVGFESpecularLightingElement;
	feSpotLight: SVGFESpotLightElement;
	feTile: SVGFETileElement;
	feTurbulence: SVGFETurbulenceElement;
	desc: SVGDescElement;
	metadata: SVGMetadataElement;
	animate: SVGAnimateElement;
	animateMotion: SVGAnimateMotionElement;
	animateTransform: SVGAnimateTransformElement;
	mpath: SVGMPathElement;
	set: SVGSetElement;
	switch: SVGSwitchElement;
	view: SVGViewElement;
	discard: SVGElement;
	math: MathMLElement;
	mrow: MathMLElement;
	mi: MathMLElement;
	mn: MathMLElement;
	mo: MathMLElement;
	mfrac: MathMLElement;
	msup: MathMLElement;
	msub: MathMLElement;
	msubsup: MathMLElement;
	msqrt: MathMLElement;
	mroot: MathMLElement;
	mtext: MathMLElement;
	mtable: MathMLElement;
	mtr: MathMLElement;
	mtd: MathMLElement;
	mspace: MathMLElement;
	mstyle: MathMLElement;
	mover: MathMLElement;
	munder: MathMLElement;
	munderover: MathMLElement;
	semantics: MathMLElement;
	annotation: MathMLElement;
	"annotation-xml": MathMLElement;
	mpadded: MathMLElement;
	mphantom: MathMLElement;
	ms: MathMLElement;
	merror: MathMLElement;
	mmultiscripts: MathMLElement;
	mprescripts: MathMLElement;
	none: MathMLElement;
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
		(this: void, ...args: Parameters): {
			"{@render ...} must be called with a Snippet": "import type { Snippet } from 'svelte'";
		};
	}

	export interface ComponentInternals {}

	export interface Component<
		Props extends { [key: string]: any } = {},
		Exports extends { [key: string]: any } = {},
		Bindings extends string | number | symbol = string,
	> {
		(
			this: void,
			internals: ComponentInternals,
			props: Props,
		): {
			$on?(type: string, callback: (e: any) => void): () => void;
			$set?(props: { [K in keyof Props]?: Props[K] }): void;
		} & Exports;
		element?: typeof HTMLElement;
		z_$$bindings?: Bindings;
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
	export type ToggleEventHandler<T extends EventTarget> = EventHandler<ToggleEvent, T>;
	export type HTMLAttributes<T extends EventTarget> = __MimirSvelteHTMLAttrs<T>;
	export type HTMLAnchorAttributes = __MimirSvelteAnchorAttrs;
	export type HTMLAudioAttributes = __MimirSvelteAudioAttrs;
	export type HTMLButtonAttributes = __MimirSvelteButtonAttrs;
	export type HTMLCanvasAttributes = __MimirSvelteCanvasAttrs;
	export type HTMLColAttributes = __MimirSvelteColAttrs;
	export type HTMLDetailsAttributes = __MimirSvelteDetailsAttrs;
	export type HTMLDialogAttributes = __MimirSvelteDialogAttrs;
	export type HTMLFieldsetAttributes = __MimirSvelteFieldsetAttrs;
	export type HTMLFormAttributes = __MimirSvelteFormAttrs;
	export type HTMLImgAttributes = __MimirSvelteImgAttrs;
	export type HTMLInputAttributes = __MimirSvelteInputAttrs;
	export type HTMLLabelAttributes = __MimirSvelteLabelAttrs;
	export type HTMLLiAttributes = __MimirSvelteLiAttrs;
	export type HTMLMeterAttributes = __MimirSvelteMeterAttrs;
	export type HTMLOlAttributes = __MimirSvelteOlAttrs;
	export type HTMLOptgroupAttributes = __MimirSvelteOptgroupAttrs;
	export type HTMLOptionAttributes = __MimirSvelteOptionAttrs;
	export type HTMLOutputAttributes = __MimirSvelteOutputAttrs;
	export type HTMLProgressAttributes = __MimirSvelteProgressAttrs;
	export type HTMLSelectAttributes = __MimirSvelteSelectAttrs;
	export type HTMLSourceAttributes = __MimirSvelteSourceAttrs;
	export type HTMLTdAttributes = __MimirSvelteTdAttrs;
	export type HTMLTextareaAttributes = __MimirSvelteTextareaAttrs;
	export type HTMLThAttributes = __MimirSvelteThAttrs;
	export type HTMLTimeAttributes = __MimirSvelteTimeAttrs;
	export type HTMLTrackAttributes = __MimirSvelteTrackAttrs;
	export type HTMLVideoAttributes = __MimirSvelteVideoAttrs;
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
