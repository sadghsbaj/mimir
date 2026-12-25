#+vet explicit-allocators
package astro_check

import "core:mem"
import "core:os"
import "core:strings"

// Virtual path for Mimir's embedded Astro ambient declaration prelude.
ASTRO_PRELUDE_PATH :: "<mimir-astro-prelude>/astro.d.ts"

// Compact, high-signal Astro ambient `.d.ts` prelude:
// - Cleanly declaration-merges with BOTH `packages/check/libs/prelude.odin` AND official `lib.dom.d.ts`
//   (zero conflicting global `var`/`type` redeclarations)
// - `astroHTML.JSX` strongly-typed lowercase HTML/SVG/slot/script/style attributes & directives
// - `declare namespace App { interface Locals {} }`
// - `declare module "astro"` and `declare module "astro/types"`
// - Virtual modules (`astro:content`, `astro:actions`, `astro:transitions`, `astro:assets`, etc.)
// - Asset wildcard declarations (`*.svg`, `*.png`, `*.md`, `*.css`, `*?raw`, `*?url`, etc.)
// - `ImportMetaEnv` / `ImportMeta` interface augmentation
// - Ambient `Astro` & `Fragment` globals and pure-TS lowering helpers (`__mimir_astro_*`)
ASTRO_PRELUDE_DTS :: `
// =============================================================================
// ImportMeta & App Namespace (cleanly merges with user env.d.ts & Vite/DOM libs)
// =============================================================================

interface ImportMetaEnv {
	readonly BASE_URL: string;
	readonly MODE: string;
	readonly DEV: boolean;
	readonly PROD: boolean;
	readonly SSR: boolean;
	readonly SITE: string;
	readonly ASSETS_PREFIX?: string;
	[key: string]: any;
}

interface ImportMeta {
	readonly env: ImportMetaEnv;
	readonly url: string;
	glob<T = unknown>(pattern: string | string[], options: { eager: true; [key: string]: any }): Record<string, T>;
	glob<T = unknown>(pattern: string | string[], options?: { eager?: false; [key: string]: any }): Record<string, () => Promise<T>>;
	glob<T = unknown>(pattern: string | string[], options: { eager: boolean; [key: string]: any }): Record<string, T | (() => Promise<T>)>;
}

declare namespace App {
	interface Locals {}
}

// =============================================================================
// Astro HTML / JSX Element & Attribute Definitions (astroHTML.JSX)
// =============================================================================

declare namespace astroHTML {
	export namespace JSX {
		export type HTMLAttributeAnchorTarget = "_self" | "_blank" | "_parent" | "_top" | (string & {});

		export interface CSSProperties {
			[key: string]: string | number | null | undefined;
		}

		export interface TransitionAnimation {
			name: string;
			delay?: number | string;
			duration?: number | string;
			easing?: string;
			fillMode?: string;
			direction?: string;
		}

		export interface TransitionAnimationPair {
			old: TransitionAnimation | TransitionAnimation[];
			new: TransitionAnimation | TransitionAnimation[];
		}

		export interface TransitionDirectionalAnimations {
			forwards: TransitionAnimationPair;
			backwards: TransitionAnimationPair;
		}

		export interface AstroBuiltinAttributes {
			"class:list"?: any;
			"set:html"?: any;
			"set:text"?: any;
			"is:raw"?: boolean;
			"transition:name"?: string;
			"transition:animate"?: "initial" | "fade" | "slide" | "none" | TransitionDirectionalAnimations;
			"transition:persist"?: boolean | string;
			"transition:persist-props"?: boolean;
		}

		export interface AstroScriptAttributes extends HTMLAttributes {
			"is:inline"?: boolean;
			"define:vars"?: Record<string, any>;
			"data-astro-rerun"?: boolean;
			src?: string | null | undefined;
			type?: string | null | undefined;
			async?: boolean | null | undefined;
			defer?: boolean | null | undefined;
			nomodule?: boolean | null | undefined;
			crossorigin?: string | null | undefined;
			integrity?: string | null | undefined;
			referrerpolicy?: string | null | undefined;
			blocking?: string | null | undefined;
			fetchpriority?: "high" | "low" | "auto" | null | undefined;
		}

		export interface AstroStyleAttributes extends HTMLAttributes {
			"is:global"?: boolean;
			"is:inline"?: boolean;
			"define:vars"?: Record<string, any>;
			lang?: string | null | undefined;
			media?: string | null | undefined;
			blocking?: string | null | undefined;
		}

		export interface AstroSlotAttributes {
			name?: string | null | undefined;
			"is:inline"?: boolean;
		}

		// Inline HTML event handler attributes in Astro templates are strings (serialized into HTML).
		export interface DOMAttributes {
			onabort?: string | null | undefined;
			onanimationend?: string | null | undefined;
			onanimationiteration?: string | null | undefined;
			onanimationstart?: string | null | undefined;
			onauxclick?: string | null | undefined;
			onbeforeinput?: string | null | undefined;
			onbeforetoggle?: string | null | undefined;
			onblur?: string | null | undefined;
			oncancel?: string | null | undefined;
			oncanplay?: string | null | undefined;
			onchange?: string | null | undefined;
			onclick?: string | null | undefined;
			onclose?: string | null | undefined;
			oncontextmenu?: string | null | undefined;
			oncopy?: string | null | undefined;
			oncut?: string | null | undefined;
			ondblclick?: string | null | undefined;
			ondrag?: string | null | undefined;
			ondragend?: string | null | undefined;
			ondragenter?: string | null | undefined;
			ondragleave?: string | null | undefined;
			ondragover?: string | null | undefined;
			ondragstart?: string | null | undefined;
			ondrop?: string | null | undefined;
			onended?: string | null | undefined;
			onerror?: string | null | undefined;
			onfocus?: string | null | undefined;
			onfocusin?: string | null | undefined;
			onfocusout?: string | null | undefined;
			onformdata?: string | null | undefined;
			oninput?: string | null | undefined;
			oninvalid?: string | null | undefined;
			onkeydown?: string | null | undefined;
			onkeypress?: string | null | undefined;
			onkeyup?: string | null | undefined;
			onload?: string | null | undefined;
			onloadeddata?: string | null | undefined;
			onloadedmetadata?: string | null | undefined;
			onmousedown?: string | null | undefined;
			onmouseenter?: string | null | undefined;
			onmouseleave?: string | null | undefined;
			onmousemove?: string | null | undefined;
			onmouseout?: string | null | undefined;
			onmouseover?: string | null | undefined;
			onmouseup?: string | null | undefined;
			onpaste?: string | null | undefined;
			onpause?: string | null | undefined;
			onplay?: string | null | undefined;
			onplaying?: string | null | undefined;
			onpointercancel?: string | null | undefined;
			onpointerdown?: string | null | undefined;
			onpointerenter?: string | null | undefined;
			onpointerleave?: string | null | undefined;
			onpointermove?: string | null | undefined;
			onpointerout?: string | null | undefined;
			onpointerover?: string | null | undefined;
			onpointerup?: string | null | undefined;
			onreset?: string | null | undefined;
			onresize?: string | null | undefined;
			onscroll?: string | null | undefined;
			onscrollend?: string | null | undefined;
			onselect?: string | null | undefined;
			onsubmit?: string | null | undefined;
			ontoggle?: string | null | undefined;
			ontouchcancel?: string | null | undefined;
			ontouchend?: string | null | undefined;
			ontouchmove?: string | null | undefined;
			ontouchstart?: string | null | undefined;
			ontransitionend?: string | null | undefined;
			onwheel?: string | null | undefined;
		}

		export interface AriaAttributes {
			"aria-activedescendant"?: string | null | undefined;
			"aria-atomic"?: boolean | "true" | "false" | null | undefined;
			"aria-autocomplete"?: "none" | "inline" | "list" | "both" | null | undefined;
			"aria-braillelabel"?: string | null | undefined;
			"aria-brailleroledescription"?: string | null | undefined;
			"aria-busy"?: boolean | "true" | "false" | null | undefined;
			"aria-checked"?: boolean | "true" | "false" | "mixed" | null | undefined;
			"aria-colcount"?: number | string | null | undefined;
			"aria-colindex"?: number | string | null | undefined;
			"aria-colindextext"?: string | null | undefined;
			"aria-colspan"?: number | string | null | undefined;
			"aria-controls"?: string | null | undefined;
			"aria-current"?: boolean | "true" | "false" | "page" | "step" | "location" | "date" | "time" | null | undefined;
			"aria-describedby"?: string | null | undefined;
			"aria-description"?: string | null | undefined;
			"aria-details"?: string | null | undefined;
			"aria-disabled"?: boolean | "true" | "false" | null | undefined;
			"aria-dropeffect"?: "none" | "copy" | "execute" | "link" | "move" | "popup" | null | undefined;
			"aria-errormessage"?: string | null | undefined;
			"aria-expanded"?: boolean | "true" | "false" | null | undefined;
			"aria-flowto"?: string | null | undefined;
			"aria-grabbed"?: boolean | "true" | "false" | null | undefined;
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
			"aria-relevant"?: string | null | undefined;
			"aria-required"?: boolean | "true" | "false" | null | undefined;
			"aria-roledescription"?: string | null | undefined;
			"aria-rowcount"?: number | string | null | undefined;
			"aria-rowindex"?: number | string | null | undefined;
			"aria-rowindextext"?: string | null | undefined;
			"aria-rowspan"?: number | string | null | undefined;
			"aria-selected"?: boolean | "true" | "false" | null | undefined;
			"aria-setsize"?: number | string | null | undefined;
			"aria-sort"?: "none" | "ascending" | "descending" | "other" | null | undefined;
			"aria-valuemax"?: number | string | null | undefined;
			"aria-valuemin"?: number | string | null | undefined;
			"aria-valuenow"?: number | string | null | undefined;
			"aria-valuetext"?: string | null | undefined;
		}

		export interface HTMLAttributes extends DOMAttributes, AriaAttributes, AstroBuiltinAttributes {
			accesskey?: string | null | undefined;
			autocapitalize?: string | null | undefined;
			autofocus?: boolean | null | undefined;
			class?: string | null | undefined;
			contenteditable?: boolean | "true" | "false" | "inherit" | "plaintext-only" | null | undefined;
			dir?: string | null | undefined;
			draggable?: boolean | "true" | "false" | null | undefined;
			enterkeyhint?: string | null | undefined;
			exportparts?: string | null | undefined;
			hidden?: boolean | string | null | undefined;
			id?: string | null | undefined;
			inert?: boolean | null | undefined;
			inputmode?: string | null | undefined;
			is?: string | null | undefined;
			itemid?: string | null | undefined;
			itemprop?: string | null | undefined;
			itemref?: string | null | undefined;
			itemscope?: boolean | null | undefined;
			itemtype?: string | null | undefined;
			lang?: string | null | undefined;
			nonce?: string | null | undefined;
			part?: string | null | undefined;
			popover?: boolean | "auto" | "manual" | "hint" | "" | null | undefined;
			role?: string | null | undefined;
			slot?: string | null | undefined;
			spellcheck?: boolean | "true" | "false" | null | undefined;
			style?: string | CSSProperties | null | undefined;
			tabindex?: number | string | null | undefined;
			title?: string | null | undefined;
			translate?: "yes" | "no" | "" | null | undefined;
			writingsuggestions?: boolean | "true" | "false" | "" | null | undefined;
			xmlns?: string | null | undefined;
		}

		export interface AnchorHTMLAttributes extends HTMLAttributes {
			download?: any;
			href?: string | URL | null | undefined;
			hreflang?: string | null | undefined;
			media?: string | null | undefined;
			ping?: string | null | undefined;
			referrerpolicy?: string | null | undefined;
			rel?: string | null | undefined;
			target?: HTMLAttributeAnchorTarget | null | undefined;
			type?: string | null | undefined;
		}

		export interface AreaHTMLAttributes extends HTMLAttributes {
			alt?: string | null | undefined;
			coords?: string | null | undefined;
			download?: any;
			href?: string | URL | null | undefined;
			hreflang?: string | null | undefined;
			media?: string | null | undefined;
			ping?: string | null | undefined;
			referrerpolicy?: string | null | undefined;
			rel?: string | null | undefined;
			shape?: string | null | undefined;
			target?: HTMLAttributeAnchorTarget | null | undefined;
		}

		export interface AudioHTMLAttributes extends MediaHTMLAttributes {}

		export interface BaseHTMLAttributes extends HTMLAttributes {
			href?: string | URL | null | undefined;
			target?: HTMLAttributeAnchorTarget | null | undefined;
		}

		export interface BlockquoteHTMLAttributes extends HTMLAttributes {
			cite?: string | URL | null | undefined;
		}

		export interface ButtonHTMLAttributes extends HTMLAttributes {
			command?: string | null | undefined;
			commandfor?: string | null | undefined;
			disabled?: boolean | null | undefined;
			form?: string | null | undefined;
			formaction?: string | URL | null | undefined;
			formenctype?: string | null | undefined;
			formmethod?: string | null | undefined;
			formnovalidate?: boolean | null | undefined;
			formtarget?: string | null | undefined;
			name?: string | null | undefined;
			popovertarget?: string | null | undefined;
			popovertargetaction?: "hide" | "show" | "toggle" | null | undefined;
			type?: "submit" | "reset" | "button" | null | undefined;
			value?: string | number | readonly string[] | null | undefined;
		}

		export interface CanvasHTMLAttributes extends HTMLAttributes {
			height?: number | string | null | undefined;
			width?: number | string | null | undefined;
		}

		export interface ColHTMLAttributes extends HTMLAttributes {
			span?: number | string | null | undefined;
			width?: number | string | null | undefined;
		}

		export interface ColgroupHTMLAttributes extends HTMLAttributes {
			span?: number | string | null | undefined;
		}

		export interface DataHTMLAttributes extends HTMLAttributes {
			value?: string | number | readonly string[] | null | undefined;
		}

		export interface DelHTMLAttributes extends HTMLAttributes {
			cite?: string | URL | null | undefined;
			datetime?: string | null | undefined;
		}

		export interface DetailsHTMLAttributes extends HTMLAttributes {
			name?: string | null | undefined;
			open?: boolean | null | undefined;
		}

		export interface DialogHTMLAttributes extends HTMLAttributes {
			open?: boolean | null | undefined;
		}

		export interface EmbedHTMLAttributes extends HTMLAttributes {
			height?: number | string | null | undefined;
			src?: string | URL | null | undefined;
			type?: string | null | undefined;
			width?: number | string | null | undefined;
		}

		export interface FieldsetHTMLAttributes extends HTMLAttributes {
			disabled?: boolean | null | undefined;
			form?: string | null | undefined;
			name?: string | null | undefined;
		}

		export interface FormHTMLAttributes extends HTMLAttributes {
			"accept-charset"?: string | null | undefined;
			action?: string | URL | null | undefined;
			autocomplete?: string | null | undefined;
			enctype?: string | null | undefined;
			method?: string | null | undefined;
			name?: string | null | undefined;
			novalidate?: boolean | null | undefined;
			rel?: string | null | undefined;
			target?: string | null | undefined;
		}

		export interface HtmlHTMLAttributes extends HTMLAttributes {
			manifest?: string | null | undefined;
		}

		export interface IframeHTMLAttributes extends HTMLAttributes {
			allow?: string | null | undefined;
			allowfullscreen?: boolean | null | undefined;
			height?: number | string | null | undefined;
			loading?: "eager" | "lazy" | null | undefined;
			name?: string | null | undefined;
			referrerpolicy?: string | null | undefined;
			sandbox?: string | null | undefined;
			src?: string | URL | null | undefined;
			srcdoc?: string | null | undefined;
			width?: number | string | null | undefined;
		}

		export interface ImgHTMLAttributes extends HTMLAttributes {
			alt?: string | null | undefined;
			crossorigin?: "anonymous" | "use-credentials" | "" | null | undefined;
			decoding?: "async" | "auto" | "sync" | null | undefined;
			fetchpriority?: "high" | "low" | "auto" | null | undefined;
			height?: number | string | null | undefined;
			ismap?: boolean | null | undefined;
			loading?: "eager" | "lazy" | null | undefined;
			referrerpolicy?: string | null | undefined;
			sizes?: string | null | undefined;
			src?: string | URL | null | undefined;
			srcset?: string | null | undefined;
			usemap?: string | null | undefined;
			width?: number | string | null | undefined;
		}

		export interface InputHTMLAttributes extends HTMLAttributes {
			accept?: string | null | undefined;
			alt?: string | null | undefined;
			autocomplete?: string | null | undefined;
			capture?: boolean | "user" | "environment" | null | undefined;
			checked?: boolean | null | undefined;
			dirname?: string | null | undefined;
			disabled?: boolean | null | undefined;
			form?: string | null | undefined;
			formaction?: string | URL | null | undefined;
			formenctype?: string | null | undefined;
			formmethod?: string | null | undefined;
			formnovalidate?: boolean | null | undefined;
			formtarget?: string | null | undefined;
			height?: number | string | null | undefined;
			list?: string | null | undefined;
			max?: number | string | null | undefined;
			maxlength?: number | string | null | undefined;
			min?: number | string | null | undefined;
			minlength?: number | string | null | undefined;
			multiple?: boolean | null | undefined;
			name?: string | null | undefined;
			pattern?: string | null | undefined;
			placeholder?: string | null | undefined;
			popovertarget?: string | null | undefined;
			popovertargetaction?: "hide" | "show" | "toggle" | null | undefined;
			readonly?: boolean | null | undefined;
			required?: boolean | null | undefined;
			size?: number | string | null | undefined;
			src?: string | URL | null | undefined;
			step?: number | string | null | undefined;
			type?: string | null | undefined;
			value?: string | number | readonly string[] | null | undefined;
			width?: number | string | null | undefined;
		}

		export interface InsHTMLAttributes extends HTMLAttributes {
			cite?: string | URL | null | undefined;
			datetime?: string | null | undefined;
		}

		export interface LabelHTMLAttributes extends HTMLAttributes {
			for?: string | null | undefined;
			form?: string | null | undefined;
		}

		export interface LiHTMLAttributes extends HTMLAttributes {
			value?: string | number | null | undefined;
		}

		export interface LinkHTMLAttributes extends HTMLAttributes {
			as?: string | null | undefined;
			blocking?: string | null | undefined;
			crossorigin?: "anonymous" | "use-credentials" | "" | null | undefined;
			disabled?: boolean | null | undefined;
			fetchpriority?: "high" | "low" | "auto" | null | undefined;
			href?: string | URL | null | undefined;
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

		export interface MapHTMLAttributes extends HTMLAttributes {
			name?: string | null | undefined;
		}

		export interface MediaHTMLAttributes extends HTMLAttributes {
			autoplay?: boolean | null | undefined;
			controls?: boolean | null | undefined;
			controlslist?: string | null | undefined;
			crossorigin?: "anonymous" | "use-credentials" | "" | null | undefined;
			loop?: boolean | null | undefined;
			muted?: boolean | null | undefined;
			preload?: "none" | "metadata" | "auto" | "" | null | undefined;
			src?: string | URL | null | undefined;
		}

		export interface MetaHTMLAttributes extends HTMLAttributes {
			charset?: string | null | undefined;
			content?: string | null | undefined;
			"http-equiv"?: string | null | undefined;
			media?: string | null | undefined;
			name?: string | null | undefined;
			property?: string | null | undefined;
		}

		export interface MeterHTMLAttributes extends HTMLAttributes {
			form?: string | null | undefined;
			high?: number | string | null | undefined;
			low?: number | string | null | undefined;
			max?: number | string | null | undefined;
			min?: number | string | null | undefined;
			optimum?: number | string | null | undefined;
			value?: number | string | null | undefined;
		}

		export interface ObjectHTMLAttributes extends HTMLAttributes {
			data?: string | URL | null | undefined;
			form?: string | null | undefined;
			height?: number | string | null | undefined;
			name?: string | null | undefined;
			type?: string | null | undefined;
			usemap?: string | null | undefined;
			width?: number | string | null | undefined;
		}

		export interface OlHTMLAttributes extends HTMLAttributes {
			reversed?: boolean | null | undefined;
			start?: number | string | null | undefined;
			type?: "1" | "a" | "A" | "i" | "I" | null | undefined;
		}

		export interface OptgroupHTMLAttributes extends HTMLAttributes {
			disabled?: boolean | null | undefined;
			label?: string | null | undefined;
		}

		export interface OptionHTMLAttributes extends HTMLAttributes {
			disabled?: boolean | null | undefined;
			label?: string | null | undefined;
			selected?: boolean | null | undefined;
			value?: string | number | readonly string[] | null | undefined;
		}

		export interface OutputHTMLAttributes extends HTMLAttributes {
			for?: string | null | undefined;
			form?: string | null | undefined;
			name?: string | null | undefined;
		}

		export interface ProgressHTMLAttributes extends HTMLAttributes {
			max?: number | string | null | undefined;
			value?: number | string | null | undefined;
		}

		export interface QuoteHTMLAttributes extends HTMLAttributes {
			cite?: string | URL | null | undefined;
		}

		export interface SelectHTMLAttributes extends HTMLAttributes {
			autocomplete?: string | null | undefined;
			disabled?: boolean | null | undefined;
			form?: string | null | undefined;
			multiple?: boolean | null | undefined;
			name?: string | null | undefined;
			required?: boolean | null | undefined;
			size?: number | string | null | undefined;
			value?: string | number | readonly string[] | null | undefined;
		}

		export interface SourceHTMLAttributes extends HTMLAttributes {
			height?: number | string | null | undefined;
			media?: string | null | undefined;
			sizes?: string | null | undefined;
			src?: string | URL | null | undefined;
			srcset?: string | null | undefined;
			type?: string | null | undefined;
			width?: number | string | null | undefined;
		}

		export interface TableHTMLAttributes extends HTMLAttributes {
			cellpadding?: number | string | null | undefined;
			cellspacing?: number | string | null | undefined;
			summary?: string | null | undefined;
			width?: number | string | null | undefined;
		}

		export interface TdHTMLAttributes extends HTMLAttributes {
			abbr?: string | null | undefined;
			colspan?: number | string | null | undefined;
			headers?: string | null | undefined;
			rowspan?: number | string | null | undefined;
			scope?: string | null | undefined;
		}

		export interface TemplateHTMLAttributes extends HTMLAttributes {
			shadowrootmode?: "open" | "closed" | null | undefined;
			shadowrootdelegatesfocus?: boolean | null | undefined;
			shadowrootclonable?: boolean | null | undefined;
			shadowrootserializable?: boolean | null | undefined;
		}

		export interface TextareaHTMLAttributes extends HTMLAttributes {
			autocomplete?: string | null | undefined;
			cols?: number | string | null | undefined;
			dirname?: string | null | undefined;
			disabled?: boolean | null | undefined;
			form?: string | null | undefined;
			maxlength?: number | string | null | undefined;
			minlength?: number | string | null | undefined;
			name?: string | null | undefined;
			placeholder?: string | null | undefined;
			readonly?: boolean | null | undefined;
			required?: boolean | null | undefined;
			rows?: number | string | null | undefined;
			value?: string | number | readonly string[] | null | undefined;
			wrap?: string | null | undefined;
		}

		export interface ThHTMLAttributes extends HTMLAttributes {
			abbr?: string | null | undefined;
			colspan?: number | string | null | undefined;
			headers?: string | null | undefined;
			rowspan?: number | string | null | undefined;
			scope?: "col" | "colgroup" | "row" | "rowgroup" | null | undefined;
		}

		export interface TimeHTMLAttributes extends HTMLAttributes {
			datetime?: string | null | undefined;
		}

		export interface TrackHTMLAttributes extends HTMLAttributes {
			default?: boolean | null | undefined;
			kind?: "subtitles" | "captions" | "descriptions" | "chapters" | "metadata" | null | undefined;
			label?: string | null | undefined;
			src?: string | URL | null | undefined;
			srclang?: string | null | undefined;
		}

		export interface VideoHTMLAttributes extends MediaHTMLAttributes {
			disablepictureinpicture?: boolean | null | undefined;
			disableremoteplayback?: boolean | null | undefined;
			height?: number | string | null | undefined;
			playsinline?: boolean | null | undefined;
			poster?: string | URL | null | undefined;
			width?: number | string | null | undefined;
		}

		export interface SVGAttributes extends DOMAttributes, AriaAttributes, AstroBuiltinAttributes {
			class?: string | null | undefined;
			id?: string | null | undefined;
			style?: string | CSSProperties | null | undefined;
			role?: string | null | undefined;
			tabindex?: number | string | null | undefined;
			viewBox?: string | null | undefined;
			xmlns?: string | null | undefined;
			width?: number | string | null | undefined;
			height?: number | string | null | undefined;
			fill?: string | null | undefined;
			stroke?: string | null | undefined;
			"stroke-width"?: number | string | null | undefined;
			"stroke-linecap"?: "butt" | "round" | "square" | "inherit" | null | undefined;
			"stroke-linejoin"?: "miter" | "round" | "bevel" | "inherit" | null | undefined;
			d?: string | null | undefined;
			cx?: number | string | null | undefined;
			cy?: number | string | null | undefined;
			r?: number | string | null | undefined;
			rx?: number | string | null | undefined;
			ry?: number | string | null | undefined;
			x?: number | string | null | undefined;
			y?: number | string | null | undefined;
			x1?: number | string | null | undefined;
			y1?: number | string | null | undefined;
			x2?: number | string | null | undefined;
			y2?: number | string | null | undefined;
			points?: string | null | undefined;
			transform?: string | null | undefined;
			opacity?: number | string | null | undefined;
			preserveAspectRatio?: string | null | undefined;
			[key: string]: any;
		}

		export interface MathMLAttributes extends HTMLAttributes {
			display?: "block" | "inline" | null | undefined;
			displaystyle?: boolean | "true" | "false" | null | undefined;
			mathbackground?: string | null | undefined;
			mathcolor?: string | null | undefined;
			mathsize?: string | null | undefined;
			mathvariant?: string | null | undefined;
			scriptlevel?: number | string | null | undefined;
			linethickness?: number | string | null | undefined;
			width?: number | string | null | undefined;
			height?: number | string | null | undefined;
			depth?: number | string | null | undefined;
			encoding?: string | null | undefined;
			href?: string | URL | null | undefined;
			[key: string]: any;
		}

		export interface DefinedIntrinsicElements {
			a: AnchorHTMLAttributes;
			abbr: HTMLAttributes;
			address: HTMLAttributes;
			area: AreaHTMLAttributes;
			article: HTMLAttributes;
			aside: HTMLAttributes;
			audio: AudioHTMLAttributes;
			b: HTMLAttributes;
			base: BaseHTMLAttributes;
			bdi: HTMLAttributes;
			bdo: HTMLAttributes;
			blockquote: BlockquoteHTMLAttributes;
			body: HTMLAttributes;
			br: HTMLAttributes;
			button: ButtonHTMLAttributes;
			canvas: CanvasHTMLAttributes;
			caption: HTMLAttributes;
			cite: HTMLAttributes;
			code: HTMLAttributes;
			col: ColHTMLAttributes;
			colgroup: ColgroupHTMLAttributes;
			data: DataHTMLAttributes;
			datalist: HTMLAttributes;
			dd: HTMLAttributes;
			del: DelHTMLAttributes;
			details: DetailsHTMLAttributes;
			dfn: HTMLAttributes;
			dialog: DialogHTMLAttributes;
			div: HTMLAttributes;
			dl: HTMLAttributes;
			dt: HTMLAttributes;
			em: HTMLAttributes;
			embed: EmbedHTMLAttributes;
			fieldset: FieldsetHTMLAttributes;
			figcaption: HTMLAttributes;
			figure: HTMLAttributes;
			footer: HTMLAttributes;
			form: FormHTMLAttributes;
			h1: HTMLAttributes;
			h2: HTMLAttributes;
			h3: HTMLAttributes;
			h4: HTMLAttributes;
			h5: HTMLAttributes;
			h6: HTMLAttributes;
			head: HTMLAttributes;
			header: HTMLAttributes;
			hgroup: HTMLAttributes;
			hr: HTMLAttributes;
			html: HtmlHTMLAttributes;
			i: HTMLAttributes;
			iframe: IframeHTMLAttributes;
			img: ImgHTMLAttributes;
			input: InputHTMLAttributes;
			ins: InsHTMLAttributes;
			kbd: HTMLAttributes;
			label: LabelHTMLAttributes;
			legend: HTMLAttributes;
			li: LiHTMLAttributes;
			link: LinkHTMLAttributes;
			main: HTMLAttributes;
			map: MapHTMLAttributes;
			mark: HTMLAttributes;
			menu: HTMLAttributes;
			meta: MetaHTMLAttributes;
			meter: MeterHTMLAttributes;
			nav: HTMLAttributes;
			noscript: HTMLAttributes;
			object: ObjectHTMLAttributes;
			ol: OlHTMLAttributes;
			optgroup: OptgroupHTMLAttributes;
			option: OptionHTMLAttributes;
			output: OutputHTMLAttributes;
			p: HTMLAttributes;
			picture: HTMLAttributes;
			pre: HTMLAttributes;
			progress: ProgressHTMLAttributes;
			q: QuoteHTMLAttributes;
			rp: HTMLAttributes;
			rt: HTMLAttributes;
			ruby: HTMLAttributes;
			s: HTMLAttributes;
			samp: HTMLAttributes;
			script: AstroScriptAttributes;
			search: HTMLAttributes;
			section: HTMLAttributes;
			select: SelectHTMLAttributes;
			selectedcontent: HTMLAttributes;
			slot: AstroSlotAttributes;
			small: HTMLAttributes;
			source: SourceHTMLAttributes;
			span: HTMLAttributes;
			strong: HTMLAttributes;
			style: AstroStyleAttributes;
			sub: HTMLAttributes;
			summary: HTMLAttributes;
			sup: HTMLAttributes;
			table: TableHTMLAttributes;
			tbody: HTMLAttributes;
			td: TdHTMLAttributes;
			template: TemplateHTMLAttributes;
			textarea: TextareaHTMLAttributes;
			tfoot: HTMLAttributes;
			th: ThHTMLAttributes;
			thead: HTMLAttributes;
			time: TimeHTMLAttributes;
			title: HTMLAttributes;
			tr: HTMLAttributes;
			track: TrackHTMLAttributes;
			u: HTMLAttributes;
			ul: HTMLAttributes;
			var: HTMLAttributes;
			video: VideoHTMLAttributes;
			wbr: HTMLAttributes;
			// SVG elements
			svg: SVGAttributes;
			animate: SVGAttributes;
			animateMotion: SVGAttributes;
			animateTransform: SVGAttributes;
			circle: SVGAttributes;
			clipPath: SVGAttributes;
			defs: SVGAttributes;
			desc: SVGAttributes;
			discard: SVGAttributes;
			ellipse: SVGAttributes;
			feBlend: SVGAttributes;
			feColorMatrix: SVGAttributes;
			feComponentTransfer: SVGAttributes;
			feComposite: SVGAttributes;
			feConvolveMatrix: SVGAttributes;
			feDiffuseLighting: SVGAttributes;
			feDisplacementMap: SVGAttributes;
			feDistantLight: SVGAttributes;
			feDropShadow: SVGAttributes;
			feFlood: SVGAttributes;
			feFuncA: SVGAttributes;
			feFuncB: SVGAttributes;
			feFuncG: SVGAttributes;
			feFuncR: SVGAttributes;
			feGaussianBlur: SVGAttributes;
			feImage: SVGAttributes;
			feMerge: SVGAttributes;
			feMergeNode: SVGAttributes;
			feMorphology: SVGAttributes;
			feOffset: SVGAttributes;
			fePointLight: SVGAttributes;
			feSpecularLighting: SVGAttributes;
			feSpotLight: SVGAttributes;
			feTile: SVGAttributes;
			feTurbulence: SVGAttributes;
			filter: SVGAttributes;
			foreignObject: SVGAttributes;
			g: SVGAttributes;
			image: SVGAttributes;
			line: SVGAttributes;
			linearGradient: SVGAttributes;
			marker: SVGAttributes;
			mask: SVGAttributes;
			metadata: SVGAttributes;
			mpath: SVGAttributes;
			path: SVGAttributes;
			pattern: SVGAttributes;
			polygon: SVGAttributes;
			polyline: SVGAttributes;
			radialGradient: SVGAttributes;
			rect: SVGAttributes;
			set: SVGAttributes;
			stop: SVGAttributes;
			switch: SVGAttributes;
			symbol: SVGAttributes;
			text: SVGAttributes;
			textPath: SVGAttributes;
			tspan: SVGAttributes;
			use: SVGAttributes;
			view: SVGAttributes;
			// MathML elements
			math: MathMLAttributes;
			mrow: MathMLAttributes;
			mi: MathMLAttributes;
			mn: MathMLAttributes;
			mo: MathMLAttributes;
			mfrac: MathMLAttributes;
			msup: MathMLAttributes;
			msub: MathMLAttributes;
			msubsup: MathMLAttributes;
			msqrt: MathMLAttributes;
			mroot: MathMLAttributes;
			mtext: MathMLAttributes;
			mtable: MathMLAttributes;
			mtr: MathMLAttributes;
			mtd: MathMLAttributes;
			mspace: MathMLAttributes;
			mstyle: MathMLAttributes;
			mover: MathMLAttributes;
			munder: MathMLAttributes;
			munderover: MathMLAttributes;
			semantics: MathMLAttributes;
			annotation: MathMLAttributes;
			"annotation-xml": MathMLAttributes;
			mpadded: MathMLAttributes;
			mphantom: MathMLAttributes;
			ms: MathMLAttributes;
			merror: MathMLAttributes;
			mmultiscripts: MathMLAttributes;
			mprescripts: MathMLAttributes;
			none: MathMLAttributes;
		}
	}
}

// =============================================================================
// Core Astro Modules (astro and astro/types)
// =============================================================================

declare module "astro" {
	export interface AstroCookieGetOptions {
		decode?: (value: string) => string;
	}

	export interface AstroCookieSetOptions {
		domain?: string;
		expires?: Date;
		httpOnly?: boolean;
		maxAge?: number;
		path?: string;
		sameSite?: boolean | "lax" | "none" | "strict";
		secure?: boolean;
		encode?: (value: string) => string;
		partitioned?: boolean;
	}

	export interface AstroCookieDeleteOptions {
		domain?: string;
		path?: string;
	}

	export interface AstroCookie {
		value: string;
		json(): any;
		number(): number;
		boolean(): boolean;
	}

	export interface AstroCookies {
		get(key: string, options?: AstroCookieGetOptions): AstroCookie | undefined;
		has(key: string, options?: AstroCookieGetOptions): boolean;
		set(key: string, value: string | Record<string, any>, options?: AstroCookieSetOptions): void;
		delete(key: string, options?: AstroCookieDeleteOptions): void;
		merge(cookies: AstroCookies): void;
		headers(): IterableIterator<string>;
	}

	export interface AstroSession {
		get<T = any>(key: string): Promise<T | undefined>;
		set(key: string, value: any, options?: { ttl?: number }): void;
		delete(key: string): void;
		destroy(): void;
		regenerate(): Promise<void>;
		load(id: string): Promise<void>;
	}

	export interface AstroCSP {
		insertDirective(directive: string): void;
		insertStyleResource(resource: string): void;
		insertStyleHash(hash: string): void;
		insertScriptResource(resource: string): void;
		insertScriptHash(hash: string): void;
	}

	export interface AstroSlots {
		has(slotName: string): boolean;
		render(slotName: string, args?: any[]): Promise<string>;
	}

	export interface AstroComponentFactory {
		(props: any): any;
		isAstroComponentFactory?: boolean;
		moduleId?: string;
	}

	export type ComponentProps<T extends (...args: any) => any> =
		T extends (props: infer P, ...args: any) => any ? P : never;

	export type HTMLTag = keyof astroHTML.JSX.DefinedIntrinsicElements;

	export type HTMLAttributes<Tag extends HTMLTag> = astroHTML.JSX.DefinedIntrinsicElements[Tag];

	export type Polymorphic<Attributes extends { as: HTMLTag }> =
		Attributes & Omit<HTMLAttributes<Attributes["as"]>, keyof Attributes>;

	export type SvgComponent = ((props: astroHTML.JSX.SVGAttributes) => any) & {
		isAstroComponentFactory?: boolean;
	};

	export type Params = Record<string, string | number | undefined>;

	export interface GetStaticPathsItem {
		params: Params;
		props?: Record<string, any>;
	}

	export type GetStaticPathsResult = GetStaticPathsItem[];

	export interface Page<T = any> {
		data: T[];
		start: number;
		end: number;
		size: number;
		total: number;
		currentPage: number;
		lastPage: number;
		url: {
			current: string;
			prev: string | undefined;
			next: string | undefined;
			first: string | undefined;
			last: string | undefined;
		};
	}

	export type PaginateFunction = <T>(
		data: readonly T[],
		args?: {
			pageSize?: number;
			params?: Params;
			props?: Record<string, any>;
		},
	) => GetStaticPathsResult;

	export interface GetStaticPathsOptions {
		paginate: PaginateFunction;
		rss?: (...args: any[]) => any;
	}

	export type GetStaticPaths = (
		options: GetStaticPathsOptions,
	) => Promise<GetStaticPathsResult> | GetStaticPathsResult;

	export type InferGetStaticParamsType<T> =
		T extends (...args: any[]) => infer R
			? Awaited<R> extends readonly (infer Item)[]
				? Item extends { params: infer P }
					? P
					: never
				: never
			: never;

	export type InferGetStaticPropsType<T> =
		T extends (...args: any[]) => infer R
			? Awaited<R> extends readonly (infer Item)[]
				? Item extends { props: infer P }
					? P
					: never
				: never
			: never;

	export interface ImageMetadata {
		src: string;
		width: number;
		height: number;
		format: "png" | "jpg" | "jpeg" | "tiff" | "webp" | "gif" | "svg" | "avif";
		orientation?: number;
	}

	export type ValidRedirectStatus = 301 | 302 | 303 | 307 | 308 | 300 | 304;

	export interface AstroGlobal<
		Props = Record<string, any>,
		Self = AstroComponentFactory,
		ParamsType = Record<string, string | undefined>,
	> {
		readonly props: Props;
		readonly params: ParamsType;
		readonly request: Request;
		readonly url: URL;
		readonly site: URL | undefined;
		readonly generator: string;
		readonly response: ResponseInit & { readonly headers: Headers };
		readonly slots: AstroSlots;
		readonly self: Self;
		readonly locals: App.Locals;
		readonly cookies: AstroCookies;
		readonly clientAddress: string;
		readonly currentLocale: string | undefined;
		readonly preferredLocale: string | undefined;
		readonly preferredLocaleList: string[] | undefined;
		readonly routePattern: string;
		readonly originPathname: string;
		readonly isPrerendered: boolean;
		readonly session: AstroSession | undefined;
		readonly csp: AstroCSP | undefined;
		redirect(path: string, status?: ValidRedirectStatus): Response;
		rewrite(rewritePayload: string | URL | Request): Promise<Response>;
		getActionResult<TInput = any, TOutput = any>(
			action: any,
		): { data: TOutput; error: undefined } | { data: undefined; error: any } | undefined;
		callAction<TInput = any, TOutput = any>(
			action: any,
			input?: TInput,
		): Promise<{ data: TOutput; error: undefined } | { data: undefined; error: any }>;
		glob<T = Record<string, any>>(globStr: string): Promise<T[]>;
	}

	export interface APIContext<
		Props = Record<string, any>,
		ParamsType = Record<string, string | undefined>,
	> {
		site: URL | undefined;
		generator: string;
		url: URL;
		params: ParamsType;
		props: Props;
		request: Request;
		cookies: AstroCookies;
		locals: App.Locals;
		clientAddress: string;
		currentLocale: string | undefined;
		preferredLocale: string | undefined;
		preferredLocaleList: string[] | undefined;
		routePattern: string;
		originPathname: string;
		isPrerendered: boolean;
		session: AstroSession | undefined;
		redirect(path: string, status?: ValidRedirectStatus): Response;
		rewrite(rewritePayload: string | URL | Request): Promise<Response>;
	}

	export type APIRoute<
		Props = Record<string, any>,
		ParamsType = Record<string, string | undefined>,
	> = (context: APIContext<Props, ParamsType>) => Response | Promise<Response>;

	export type MiddlewareNext = () => Promise<Response>;

	export type MiddlewareHandler = (
		context: APIContext,
		next: MiddlewareNext,
	) => Promise<Response> | Response | Promise<void> | void;
}

declare module "astro/types" {
	export type {
		AstroCookieGetOptions,
		AstroCookieSetOptions,
		AstroCookieDeleteOptions,
		AstroCookie,
		AstroCookies,
		AstroSession,
		AstroCSP,
		AstroSlots,
		AstroComponentFactory,
		ComponentProps,
		HTMLTag,
		HTMLAttributes,
		Polymorphic,
		SvgComponent,
		Params,
		GetStaticPathsItem,
		GetStaticPathsResult,
		Page,
		PaginateFunction,
		GetStaticPathsOptions,
		GetStaticPaths,
		InferGetStaticParamsType,
		InferGetStaticPropsType,
		ImageMetadata,
		ValidRedirectStatus,
		AstroGlobal,
		APIContext,
		APIRoute,
		MiddlewareNext,
		MiddlewareHandler,
	} from "astro";
}

// =============================================================================
// Astro Virtual Modules (astro:*)
// =============================================================================

declare module "astro:content" {
	export type CollectionKey = string;

	export interface RenderResult {
		Content: (props?: Record<string, any>) => any;
		headings: { depth: number; slug: string; text: string }[];
		remarkPluginFrontmatter: Record<string, any>;
	}

	export interface CollectionEntry<C extends string = string> {
		id: string;
		slug?: string;
		collection: C;
		body?: string;
		data: Record<string, any>;
		render(): Promise<RenderResult>;
	}

	export interface ReferenceDataEntry<C extends string = string, Id extends string = string> {
		collection: C;
		id: Id;
	}

	export function defineCollection<T = any>(config: T): T;
	export function getCollection<C extends string>(
		collection: C,
		filter?: (entry: CollectionEntry<C>) => unknown,
	): Promise<CollectionEntry<C>[]>;
	export function getEntry<C extends string>(
		collection: C,
		id: string,
	): Promise<CollectionEntry<C> | undefined>;
	export function getEntry<C extends string>(
		entry: { collection: C; id: string },
	): Promise<CollectionEntry<C> | undefined>;
	export function getEntries<C extends string>(
		entries: readonly { collection: C; id: string }[],
	): Promise<CollectionEntry<C>[]>;
	export function getLiveCollection<T = any>(
		collection: string,
		filter?: any,
	): Promise<{ entries?: T[]; error?: Error }>;
	export function getLiveEntry<T = any>(
		collection: string,
		id: string | Record<string, any>,
	): Promise<{ entry?: T; error?: Error }>;
	export function render(entry: CollectionEntry<any>): Promise<RenderResult>;
	export function reference(collection: string): any;
	export const z: any;
	export namespace z {
		export type infer<T = any> = any;
		export type input<T = any> = any;
		export type output<T = any> = any;
		export type ZodType<Output = any, Def = any, Input = Output> = any;
		export type ZodTypeAny = any;
		export type ZodSchema<Output = any, Def = any, Input = Output> = any;
		export type ZodObject<T = any> = any;
		export type ZodRawShape = Record<string, any>;
		export type ZodError<T = any> = Error & { issues: any[]; errors: any[] };
		export type ZodIssue = { code: string; path: (string | number)[]; message: string };
	}
}

declare module "astro:actions" {
	export class ActionError extends Error {
		code: string;
		status: number;
		constructor(params: { code: string; message?: string });
	}

	export class ActionInputError<T = any> extends ActionError {
		fields: Partial<Record<keyof T, string[]>>;
		issues: { message: string; path: (string | number)[] }[];
	}

	export type SafeResult<TInput, TOutput> =
		| { data: TOutput; error: undefined }
		| { data: undefined; error: ActionError | ActionInputError<TInput> };

	export interface ActionClient<TOutput = any, TAccept = any, TInput = any> {
		(input?: TInput): Promise<SafeResult<TInput, TOutput>>;
		orThrow(input?: TInput): Promise<TOutput>;
		queryString: string;
	}

	export function defineAction<TInput = any, TOutput = any>(config: {
		accept?: "form" | "json";
		input?: any;
		handler: (input: TInput, context: import("astro").APIContext) => TOutput | Promise<TOutput>;
	}): ActionClient<TOutput, any, TInput>;

	export const actions: Record<string, any>;
	export function isInputError(error: unknown): error is ActionInputError;
	export function isActionError(error: unknown): error is ActionError;
	export function getActionContext(context: import("astro").APIContext): {
		action?: { calledFrom: "rpc" | "form"; name: string; handler: () => Promise<any> };
		setActionResult: (actionName: string, result: any) => void;
		serializeActionResult: (result: any) => any;
	};
}

declare module "astro:transitions" {
	export function ClientRouter(props?: { fallback?: "none" | "animate" | "swap" }): any;
	export function ViewTransitions(props?: { fallback?: "none" | "animate" | "swap" }): any;
	export function fade(opts?: { duration?: number | string }): astroHTML.JSX.TransitionDirectionalAnimations;
	export function slide(opts?: { duration?: number | string }): astroHTML.JSX.TransitionDirectionalAnimations;
	export function none(): astroHTML.JSX.TransitionDirectionalAnimations;
	export function navigate(href: string, options?: { history?: "auto" | "push" | "replace"; formData?: any; state?: any }): Promise<void>;
	export const supportsViewTransitions: boolean;
	export function transitionEnabledOnThisPage(): boolean;
	export const swapFunctions: Record<string, (...args: any[]) => any>;
}

declare module "astro:transitions/client" {
	export interface TransitionBeforePreparationEvent extends Event {
		from: URL;
		to: URL;
		direction: "forward" | "back" | string;
		navigationType: string;
		sourceElement?: Element;
		info: any;
		newDocument: Document;
		loader: () => Promise<void>;
	}

	export interface TransitionBeforeSwapEvent extends Event {
		from: URL;
		to: URL;
		direction: "forward" | "back" | string;
		navigationType: string;
		sourceElement?: Element;
		info: any;
		newDocument: Document;
		swap: () => void;
	}

	export function navigate(href: string, options?: { history?: "auto" | "push" | "replace"; formData?: any; state?: any }): Promise<void>;
	export const supportsViewTransitions: boolean;
	export function transitionEnabledOnThisPage(): boolean;
	export const swapFunctions: Record<string, (...args: any[]) => any>;
}

declare module "astro:assets" {
	export type { ImageMetadata } from "astro";

	export interface GetImageResult {
		rawOptions: Record<string, any>;
		options: Record<string, any>;
		src: string;
		srcSet: { values: { url: string; descriptor?: string }[]; attribute: string };
		attributes: Record<string, any>;
	}

	export interface UnresolvedImageTransform {
		src: string | import("astro").ImageMetadata | Promise<{ default: import("astro").ImageMetadata }>;
		width?: number;
		height?: number;
		widths?: number[];
		densities?: (number | string)[];
		quality?: number | "low" | "mid" | "high" | "max";
		format?: string;
		fit?: string;
		position?: string;
		background?: string;
		[key: string]: any;
	}

	export function Image(props: UnresolvedImageTransform & Omit<astroHTML.JSX.ImgHTMLAttributes, "src"> & { alt: string }): any;
	export function Picture(props: UnresolvedImageTransform & Omit<astroHTML.JSX.ImgHTMLAttributes, "src"> & {
		alt: string;
		formats?: string[];
		fallbackFormat?: string;
		pictureAttributes?: astroHTML.JSX.HTMLAttributes;
	}): any;
	export function Font(props: { cssVariable: string; preload?: boolean | { weight?: string | number; style?: string; subset?: string }[] }): any;
	export function getImage(options: UnresolvedImageTransform): Promise<GetImageResult>;
	export function inferRemoteSize(url: string): Promise<{ width: number; height: number; format: string }>;
}

declare module "astro:env/client" {
	export function getSecret(key: string): string | undefined;
}

declare module "astro:env/server" {
	export function getSecret(key: string): string | undefined;
}

declare module "astro:middleware" {
	export function defineMiddleware(fn: import("astro").MiddlewareHandler): import("astro").MiddlewareHandler;
	export function sequence(...handlers: import("astro").MiddlewareHandler[]): import("astro").MiddlewareHandler;
	export function createContext(opts: { request: Request; params?: Record<string, string | undefined>; locals?: App.Locals }): import("astro").APIContext;
	export function trySerializeLocals(value: unknown): string;
}

declare module "astro:i18n" {
	export interface GetLocaleOptions {
		normalizeLocale?: boolean;
		prependWith?: string;
	}
	export function getRelativeLocaleUrl(locale: string, path?: string, options?: GetLocaleOptions): string;
	export function getAbsoluteLocaleUrl(locale: string, path?: string, options?: GetLocaleOptions): string;
	export function getRelativeLocaleUrlList(path?: string, options?: GetLocaleOptions): string[];
	export function getAbsoluteLocaleUrlList(path?: string, options?: GetLocaleOptions): string[];
	export function getPathByLocale(locale: string): string;
	export function getLocaleByPath(path: string): string;
	export function redirectToDefaultLocale(context: import("astro").APIContext, statusCode?: import("astro").ValidRedirectStatus): Promise<Response>;
	export function redirectToFallback(context: import("astro").APIContext, response: Response): Promise<Response>;
	export function notFound(context: import("astro").APIContext, response?: Response): Promise<Response> | undefined;
	export function middleware(options: { redirectToDefaultLocale: boolean; prefixDefaultLocale: boolean; fallbackType: "redirect" | "rewrite" }): import("astro").MiddlewareHandler;
	export function requestHasLocale(context: import("astro").APIContext): boolean;
}

declare module "astro:prefetch" {
	export function prefetch(url: string, options?: { ignoreSlowConnection?: boolean; eagerness?: "immediate" | "eager" | "moderate" | "conservative" }): void;
}

declare module "astro:container" {
	export class experimental_AstroContainer {
		static create(options?: Record<string, any>): Promise<experimental_AstroContainer>;
		renderToString(component: any, options?: Record<string, any>): Promise<string>;
		renderToResponse(component: any, options?: Record<string, any>): Promise<Response>;
	}
}

declare module "astro:components" {
	export function Code(props: { code: string; lang?: string; theme?: any; wrap?: boolean; inline?: boolean; [key: string]: any }): any;
	export function Debug(props: { [key: string]: any }): any;
	export function Prism(props: { code: string; lang?: string; class?: string }): any;
}

declare module "astro:config/server" {
	export const site: string | undefined;
	export const base: string;
	export const trailingSlash: "always" | "never" | "ignore";
	export const build: Record<string, any>;
	export const i18n: Record<string, any> | undefined;
	export const outDir: URL;
}

declare module "astro:config/client" {
	export const site: string | undefined;
	export const base: string;
	export const trailingSlash: "always" | "never" | "ignore";
	export const i18n: Record<string, any> | undefined;
}

declare module "astro:schema" {
	export const z: any;
	export namespace z {
		export type infer<T = any> = any;
		export type input<T = any> = any;
		export type output<T = any> = any;
		export type ZodType<Output = any, Def = any, Input = Output> = any;
		export type ZodTypeAny = any;
		export type ZodSchema<Output = any, Def = any, Input = Output> = any;
		export type ZodObject<T = any> = any;
		export type ZodRawShape = Record<string, any>;
		export type ZodError<T = any> = Error & { issues: any[]; errors: any[] };
		export type ZodIssue = { code: string; path: (string | number)[]; message: string };
	}
}

declare module "astro/zod" {
	export const z: any;
	export namespace z {
		export type infer<T = any> = any;
		export type input<T = any> = any;
		export type output<T = any> = any;
		export type ZodType<Output = any, Def = any, Input = Output> = any;
		export type ZodTypeAny = any;
		export type ZodSchema<Output = any, Def = any, Input = Output> = any;
		export type ZodObject<T = any> = any;
		export type ZodRawShape = Record<string, any>;
		export type ZodError<T = any> = Error & { issues: any[]; errors: any[] };
		export type ZodIssue = { code: string; path: (string | number)[]; message: string };
	}
	export type ZodType<Output = any, Def = any, Input = Output> = any;
	export type ZodTypeAny = any;
	export type ZodSchema<Output = any, Def = any, Input = Output> = any;
	export type ZodObject<T = any> = any;
	export type ZodRawShape = Record<string, any>;
	export type ZodError<T = any> = Error & { issues: any[]; errors: any[] };
	export type ZodIssue = { code: string; path: (string | number)[]; message: string };
	export type SafeParseSuccess<Output = any> = { success: true; data: Output; error?: never };
	export type SafeParseError<Input = any> = { success: false; error: ZodError<Input>; data?: never };
	export type SafeParseReturnType<Input = any, Output = Input> =
		| SafeParseSuccess<Output>
		| SafeParseError<Input>;
	export type infer<T = any> = any;
	export type input<T = any> = any;
	export type output<T = any> = any;

	export const string: (...args: any[]) => any;
	export const number: (...args: any[]) => any;
	export const bigint: (...args: any[]) => any;
	export const boolean: (...args: any[]) => any;
	export const date: (...args: any[]) => any;
	export const symbol: (...args: any[]) => any;
	export const any: (...args: any[]) => any;
	export const unknown: (...args: any[]) => any;
	export const never: (...args: any[]) => any;
	export const literal: (...args: any[]) => any;
	export const array: (...args: any[]) => any;
	export const object: (...args: any[]) => any;
	export const strictObject: (...args: any[]) => any;
	export const looseObject: (...args: any[]) => any;
	export const union: (...args: any[]) => any;
	export const discriminatedUnion: (...args: any[]) => any;
	export const intersection: (...args: any[]) => any;
	export const tuple: (...args: any[]) => any;
	export const record: (...args: any[]) => any;
	export const map: (...args: any[]) => any;
	export const set: (...args: any[]) => any;
	export const lazy: (...args: any[]) => any;
	export const promise: (...args: any[]) => any;
	export const custom: (...args: any[]) => any;
	export const coerce: any;
	export const preprocess: (...args: any[]) => any;
	export const nullable: (...args: any[]) => any;
	export const optional: (...args: any[]) => any;
	export const nativeEnum: (...args: any[]) => any;
	export const pipe: (...args: any[]) => any;
	export const transform: (...args: any[]) => any;
	export const refine: (...args: any[]) => any;
	export const superRefine: (...args: any[]) => any;
	export const email: (...args: any[]) => any;
	export const url: (...args: any[]) => any;
	export const uuid: (...args: any[]) => any;
	export const iso: any;
	export const treeifyError: (...args: any[]) => any;
	export const flattenError: (...args: any[]) => any;
	export const prettifyError: (...args: any[]) => any;
	export default z;
}

declare module "astro/loaders" {
	export interface GlobOptions {
		pattern: string | string[];
		base?: string | URL;
		generateId?: (options: {
			entry: string;
			base: URL;
			data: Record<string, unknown>;
		}) => string;
		retainBody?: boolean;
	}

	export interface FileOptions {
		parser?: (
			text: string,
		) => Record<string, Record<string, unknown>> | Array<Record<string, unknown>>;
	}

	export interface LoaderContext {
		collection: string;
		store: any;
		meta: any;
		logger: any;
		config: any;
		parseData: <T extends Record<string, unknown>>(props: {
			id: string;
			data: T;
			filePath?: string;
		}) => Promise<T>;
		renderMarkdown?: (markdown: string) => Promise<any>;
		generateDigest: (data: Record<string, unknown> | string) => string;
		watcher?: any;
		refreshContextData?: Record<string, unknown>;
	}

	export interface Loader {
		name: string;
		load: (context: LoaderContext) => Promise<void>;
		schema?: any;
	}

	export interface LiveLoader<
		TData extends Record<string, unknown> = Record<string, unknown>,
		TEntryFilter extends Record<string, unknown> = never,
		TCollectionFilter extends Record<string, unknown> = never,
		TError extends Error = Error,
	> {
		name: string;
		loadCollection: (context: {
			filter?: TCollectionFilter;
		}) => Promise<
			| {
					entries: Array<{
						id: string;
						data: TData;
						rendered?: { html: string };
						cacheHint?: any;
					}>;
			  }
			| { error: TError }
		>;
		loadEntry: (context: {
			filter: TEntryFilter | { id: string };
		}) => Promise<
			| {
					id: string;
					data: TData;
					rendered?: { html: string };
					cacheHint?: any;
			  }
			| { error: TError }
			| undefined
		>;
	}

	export function glob(options: GlobOptions): Loader;
	export function file(fileName: string, options?: FileOptions): Loader;
}

declare module "astro:static-paths" {
	export const getStaticPaths: import("astro").GetStaticPaths;
}

// =============================================================================
// Asset & Content Wildcard Modules
// =============================================================================

declare module "*.svg" {
	const Svg: import("astro").SvgComponent;
	export default Svg;
}

declare module "*.png" {
	const src: import("astro").ImageMetadata;
	export default src;
}

declare module "*.jpg" {
	const src: import("astro").ImageMetadata;
	export default src;
}

declare module "*.jpeg" {
	const src: import("astro").ImageMetadata;
	export default src;
}

declare module "*.gif" {
	const src: import("astro").ImageMetadata;
	export default src;
}

declare module "*.webp" {
	const src: import("astro").ImageMetadata;
	export default src;
}

declare module "*.avif" {
	const src: import("astro").ImageMetadata;
	export default src;
}

declare module "*.md" {
	export const frontmatter: Record<string, any>;
	export const file: string;
	export const url: string | undefined;
	export function rawContent(): string;
	export function compiledContent(): Promise<string>;
	export function getHeadings(): { depth: number; slug: string; text: string }[];
	export function Content(props?: Record<string, any>): any;
	export default Content;
}

declare module "*.mdx" {
	export const frontmatter: Record<string, any>;
	export const file: string;
	export const url: string | undefined;
	export function getHeadings(): { depth: number; slug: string; text: string }[];
	export function Content(props?: Record<string, any>): any;
	export default Content;
}

declare module "*.css" {}

declare module "*.module.css" {
	const classes: { readonly [key: string]: string };
	export default classes;
}

declare module "*?raw" {
	const src: string;
	export default src;
}

declare module "*?url" {
	const src: string;
	export default src;
}

// =============================================================================
// Ambient Astro Globals & Pure-TS Lowering Helpers
// =============================================================================

declare const Astro: Readonly<import("astro").AstroGlobal>;
declare const Fragment: any;

declare interface __MimirAstroElement {
	readonly __brand: "mimir_astro_element";
}

declare const __mimir_astro_el_val: __MimirAstroElement;

declare function __mimir_astro_comp(comp: any, props: any, hasChildren?: boolean): __MimirAstroElement;

declare function __mimir_astro_el<K extends keyof astroHTML.JSX.DefinedIntrinsicElements>(
	tag: K,
	attrs?: astroHTML.JSX.DefinedIntrinsicElements[K],
): __MimirAstroElement;
declare function __mimir_astro_el(
	tag: ` + "`${string}-${string}`" + `,
	attrs?: astroHTML.JSX.HTMLAttributes & { [key: string]: any },
): __MimirAstroElement;
declare function __mimir_astro_el(
	tag: string,
	attrs?: astroHTML.JSX.HTMLAttributes,
): __MimirAstroElement;

declare function __mimir_astro_directive_client_load(val: boolean): void;
declare function __mimir_astro_directive_client_idle(val: boolean | { timeout?: number }): void;
declare function __mimir_astro_directive_client_visible(val: boolean | { rootMargin?: string }): void;
declare function __mimir_astro_directive_client_media(val: string): void;
declare function __mimir_astro_directive_client_only(val: string | boolean): void;
declare function __mimir_astro_directive_client_custom(val: any): void;
declare function __mimir_astro_directive_server_defer(val: boolean): void;
declare function __mimir_astro_directive_transition_name(val: string): void;
declare function __mimir_astro_directive_transition_animate(
	val: "initial" | "fade" | "slide" | "none" | astroHTML.JSX.TransitionDirectionalAnimations,
): void;
declare function __mimir_astro_directive_transition_persist(val: boolean | string): void;
declare function __mimir_astro_directive_transition_persist_props(val: boolean): void;
declare function __mimir_astro_directive_is_raw(val: boolean): void;
declare function __mimir_astro_directive_set_html(val: any): void;
declare function __mimir_astro_directive_set_text(val: any): void;
declare function __mimir_astro_directive_class_list(val: any): void;
declare function __mimir_astro_directive_define_vars(val: Record<string, any>): void;
declare function __mimir_astro_slot_attr(val: string | null | undefined): void;
`

@(private = "file", rodata)
_ASTRO_CONFIG_FILES := [5]string{
	"astro.config.mjs",
	"astro.config.mts",
	"astro.config.ts",
	"astro.config.js",
	"astro.config.cjs",
}

@(private = "file")
_ASTRO_SRC_SCAN_MAX_DEPTH :: 6

// Returns true iff the workspace or explicit target paths actually use Astro, so
// `ASTRO_PRELUDE_DTS` is injected only for Astro projects / `.astro` files and never
// shadows `vite/client` `ImportMeta.glob` or wastes parse/bind time on non-Astro repos.
@(require_results)
workspace_uses_astro :: proc(
	project_root: string,
	target_paths: []string,
	allocator: mem.Allocator,
) -> bool {
	// 1. Explicit `.astro` target path (e.g. `mimir check foo.astro` without astro.config.*).
	for p in target_paths {
		if _path_is_astro(p) {
			return true
		}
	}

	if len(project_root) == 0 {
		return false
	}

	// 2. Astro config file at project root (`astro.config.{mjs,mts,ts,js,cjs}`).
	for cfg_name in _ASTRO_CONFIG_FILES {
		if cfg_path, j_err := os.join_path({project_root, cfg_name}, allocator); j_err == .None {
			exists := os.is_file(cfg_path)
			delete(cfg_path, allocator)
			if exists {
				return true
			}
		}
	}

	// 3. `package.json` declares `"astro"` in dependencies / devDependencies / peerDependencies / optionalDependencies.
	if pkg_path, j_err := os.join_path({project_root, "package.json"}, allocator); j_err == .None {
		defer delete(pkg_path, allocator)
		if os.is_file(pkg_path) {
			if pkg_bytes, r_err := os.read_entire_file(pkg_path, allocator); r_err == nil {
				has_dep := _package_json_has_astro_dep(string(pkg_bytes))
				delete(pkg_bytes, allocator)
				if has_dep {
					return true
				}
			}
		}
	}

	// 4. Fallback: top-level `*.astro` file in `project_root` or any `*.astro` under `<project_root>/src/pages`
	//    (Astro's canonical pages directory; avoids walking giant non-Astro `src/` trees).
	if _dir_has_top_level_astro_file(project_root, allocator) {
		return true
	}
	if pages_dir, j_err := os.join_path({project_root, "src", "pages"}, allocator); j_err == .None {
		defer delete(pages_dir, allocator)
		if os.is_directory(pages_dir) && _dir_contains_astro_file(pages_dir, allocator, 0) {
			return true
		}
	}

	return false
}

@(private = "file", require_results)
_path_is_astro :: proc "contextless" (path: string) -> bool {
	if len(path) < 6 {
		return false
	}
	ext := path[len(path) - 6:]
	return ext[0] == '.' &&
		(ext[1] == 'a' || ext[1] == 'A') &&
		(ext[2] == 's' || ext[2] == 'S') &&
		(ext[3] == 't' || ext[3] == 'T') &&
		(ext[4] == 'r' || ext[4] == 'R') &&
		(ext[5] == 'o' || ext[5] == 'O')
}

// Zero-allocation single-pass JSON scanner checking whether `"astro"` appears as a
// dependency key inside top-level `dependencies`, `devDependencies`, `peerDependencies`,
// or `optionalDependencies` objects in `package.json`.
@(private = "file", require_results)
_package_json_has_astro_dep :: proc "contextless" (src: string) -> bool {
	n := len(src)
	i := 0
	depth := 0
	in_dep_section := false
	dep_depth := 0

	for i < n {
		c := src[i]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == ',' {
			i += 1
			continue
		}
		if c == '{' {
			depth += 1
			i += 1
			continue
		}
		if c == '}' {
			if in_dep_section && depth == dep_depth {
				in_dep_section = false
			}
			if depth > 0 {
				depth -= 1
			}
			i += 1
			continue
		}
		if c == '[' {
			depth += 1
			i += 1
			continue
		}
		if c == ']' {
			if depth > 0 {
				depth -= 1
			}
			i += 1
			continue
		}
		if c == '"' {
			start := i + 1
			i += 1
			for i < n {
				ch := src[i]
				if ch == '\\' {
					i += 2
					continue
				}
				if ch == '"' {
					break
				}
				i += 1
			}
			if i >= n {
				break
			}
			str_val := src[start:i]
			i += 1

			// Peek next non-whitespace byte to determine whether this string is an object key (`:`).
			j := i
			for j < n && (src[j] == ' ' || src[j] == '\t' || src[j] == '\r' || src[j] == '\n') {
				j += 1
			}
			is_key := j < n && src[j] == ':'
			if !is_key {
				continue
			}
			j += 1
			for j < n && (src[j] == ' ' || src[j] == '\t' || src[j] == '\r' || src[j] == '\n') {
				j += 1
			}

			if depth == 1 && j < n && src[j] == '{' {
				if str_val == "dependencies" ||
					str_val == "devDependencies" ||
					str_val == "peerDependencies" ||
					str_val == "optionalDependencies" {
					in_dep_section = true
					dep_depth = depth + 1
				}
			} else if in_dep_section && depth == dep_depth {
				if str_val == "astro" {
					return true
				}
			}
			i = j
			continue
		}
		i += 1
	}
	return false
}

@(private = "file", require_results)
_is_skipped_astro_scan_dir :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 || name[0] == '.' {
		return true
	}
	return name == "node_modules" || name == "dist" || name == "build" || name == "coverage"
}

@(private = "file", require_results)
_dir_has_top_level_astro_file :: proc(dir: string, allocator: mem.Allocator) -> bool {
	entries, err := os.read_all_directory_by_path(dir, allocator)
	if err != nil {
		return false
	}
	defer os.file_info_slice_delete(entries, allocator)

	for fi in entries {
		if fi.type != .Directory && _path_is_astro(fi.name) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_dir_contains_astro_file :: proc(dir: string, allocator: mem.Allocator, depth: int) -> bool {
	if depth >= _ASTRO_SRC_SCAN_MAX_DEPTH {
		return false
	}
	entries, err := os.read_all_directory_by_path(dir, allocator)
	if err != nil {
		return false
	}
	defer os.file_info_slice_delete(entries, allocator)

	for fi in entries {
		if fi.type != .Directory && _path_is_astro(fi.name) {
			return true
		}
	}
	for fi in entries {
		if fi.type != .Directory || _is_skipped_astro_scan_dir(fi.name) {
			continue
		}
		if strings.has_prefix(fi.name, ".") {
			continue
		}
		if child, j_err := os.join_path({dir, fi.name}, allocator); j_err == .None {
			found := _dir_contains_astro_file(child, allocator, depth + 1)
			delete(child, allocator)
			if found {
				return true
			}
		}
	}
	return false
}
